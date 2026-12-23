<?php

declare(strict_types=1);

namespace Nexus\Dumps;

/*
 * The callbacks for the hooks of WordPress, its HTTP calls, WP-Cron and Action Scheduler. The
 * prepend file adds them to $wp_filter before WordPress loads.
 */
final class WordPress
{
    // WordPress has one database object. Its name stands in the place of a connection name.
    private const CONNECTION = 'wpdb';

    private const MAX_OPEN_CALLS = 10;

    /** @var array<string, true> */
    private static array $cronHooks = [];

    // WP-Cron gives a repeating event its next run through wp_schedule_event(). That is no event
    // that the request scheduled. So its row is left out.
    private static ?string $rescheduled = null;

    // The HTTP calls without an end, the newest last. WordPress waits for each call. So more than
    // one is open only when a hook makes a call inside another call.
    /** @var list<array{address: mixed, start: array{source: array{file: ?string, line: ?int}, time: float}}> */
    private static array $calls = [];

    public static function query(mixed $sql, mixed $seconds, mixed $start): void
    {
        Catcher::instance()->entry('query', static fn (): array => [
            'time' => \is_float($start) ? $start : null,
            'label' => self::CONNECTION,
            'text' => \is_string($sql) ? $sql : '',
            'ms' => \is_numeric($seconds) ? \round((float) $seconds * 1000, 3) : null,
        ]);
    }

    // WP-CLI can run without a wp-config.php that Nexus found. The note then has no file.
    public static function withoutSaveQueries(?string $config): void
    {
        Catcher::instance()->block('savequeries', $config === null ? null : (\realpath($config) ?: $config));
    }

    public static function scheduled(mixed $event): void
    {
        if (!\is_object($event)) {
            return;
        }

        $hook = $event->hook ?? null;

        if (!\is_string($hook) || $hook === '') {
            return;
        }

        if ($hook === self::$rescheduled) {
            self::$rescheduled = null;

            return;
        }

        $schedule = $event->schedule ?? null;

        Catcher::instance()->entry('job', static fn (): array => [
            'label' => 'scheduled',
            'text' => $hook,
            'detail' => \is_string($schedule) && $schedule !== '' ? $schedule : null,
        ]);
    }

    public static function cronRescheduled(mixed $hook): void
    {
        self::watchCron($hook);
        self::$rescheduled = \is_string($hook) ? $hook : null;
    }

    // WP-Cron runs the hook of an event with do_action() right after it took the event off the
    // schedule. The first and the last callback of the hook start and end its job.
    public static function watchCron(mixed $hook): void
    {
        self::$rescheduled = null;

        if (!\is_string($hook) || $hook === '') {
            return;
        }

        if (isset(self::$cronHooks[$hook])) {
            return;
        }

        if (!\function_exists('add_action')) {
            return;
        }

        self::$cronHooks[$hook] = true;

        \add_action($hook, static function () use ($hook): void {
            forward('WordPress', 'cronStart', $hook);
        }, \PHP_INT_MIN, 0);

        \add_action($hook, static function () use ($hook): void {
            forward('WordPress', 'cronEnd', $hook);
        }, \PHP_INT_MAX, 0);
    }

    public static function cronStart(string $hook): void
    {
        Catcher::instance()->startJob(['system' => 'cron', 'name' => $hook], "cron {$hook}");
    }

    public static function cronEnd(string $hook): void
    {
        Catcher::instance()->endJob("cron {$hook}", 'done');
    }

    public static function actionStart(mixed $id): void
    {
        if (!\is_int($id) && !\is_string($id)) {
            return;
        }

        [$hook, $group] = self::action($id);

        Catcher::instance()->startJob([
            'system' => 'action',
            'name' => $hook,
            'queue' => $group,
            'uuid' => (string) $id,
        ], "action {$id}");
    }

    public static function actionEnd(mixed $id, string $outcome): void
    {
        if (!\is_int($id) && !\is_string($id)) {
            return;
        }

        Catcher::instance()->endJob("action {$id}", $outcome);
    }

    public static function actionQueued(mixed $id): void
    {
        if (!\is_int($id) && !\is_string($id)) {
            return;
        }

        Catcher::instance()->entry('job', static function () use ($id): array {
            [$hook, $group] = self::action($id);

            return [
                'label' => 'queued',
                'text' => $hook,
                'detail' => $group,
                'ref' => (string) $id,
            ];
        });
    }

    // A plugin can answer a call itself. That call has no end. So only the newest calls stay.
    public static function calling(mixed $url): void
    {
        if (self::isCronCall($url)) {
            return;
        }

        self::$calls[] = ['address' => $url, 'start' => HttpCall::start()];
        self::$calls = \array_slice(self::$calls, -self::MAX_OPEN_CALLS);
    }

    public static function called(mixed $response, mixed $arguments, mixed $url): void
    {
        $end = \microtime(true);

        if (!\is_array($arguments) || self::isCronCall($url)) {
            return;
        }

        $call = self::endedCall($url);
        $address = \is_string($url) ? $url : ($call['address'] ?? '');

        Catcher::instance()->entry('http', static fn (): array => HttpCall::fields(
            $call['start'] ?? null,
            $end,
            \is_string($arguments['method'] ?? null) ? $arguments['method'] : 'GET',
            \is_string($address) ? $address : '',
            self::outcome($response, $arguments),
            [...self::request($arguments), ...self::answer($response, $arguments)],
        ));
    }

    // WordPress calls its own wp-cron.php with many pages. That call says nothing about the site.
    private static function isCronCall(mixed $url): bool
    {
        return \is_string($url) && \str_contains($url, '/wp-cron.php?') && \str_contains($url, 'doing_wp_cron');
    }

    // WordPress can change or empty the address after the filter. The newest call is then the one
    // that ended.
    /** @return array{address: mixed, start: array{source: array{file: ?string, line: ?int}, time: float}}|null */
    private static function endedCall(mixed $url): ?array
    {
        foreach (\array_reverse(self::$calls, true) as $index => $call) {
            if ($call['address'] === $url) {
                self::$calls = \array_slice(self::$calls, 0, $index);

                return $call;
            }
        }

        return \array_pop(self::$calls);
    }

    private static function outcome(mixed $response, array $arguments): ?string
    {
        if (\is_a($response, 'WP_Error')) {
            return HttpCall::NO_ANSWER;
        }

        if (!($arguments['blocking'] ?? true)) {
            return HttpCall::NOT_AWAITED;
        }

        $status = \is_array($response) ? $response['response']['code'] ?? null : null;

        return \is_int($status) ? (string) $status : null;
    }

    // WordPress sends an array as a form. It keeps two of the headers in arguments of their own.
    /** @return array<string, mixed> */
    private static function request(array $arguments): array
    {
        $headers = \is_array($arguments['headers'] ?? null) ? $arguments['headers'] : [];
        $body = $arguments['body'] ?? null;
        $added = ['User-Agent' => $arguments['user-agent'] ?? null];

        if (\is_array($body) && $body !== []) {
            $body = \http_build_query($body, '', '&');
            $added['Content-Type'] = 'application/x-www-form-urlencoded';
        }

        if (($arguments['cookies'] ?? []) !== []) {
            $added['Cookie'] = '';
        }

        foreach ($added as $name => $value) {
            if (HttpCall::header($headers, $name) === null) {
                $headers[$name] = $value;
            }
        }

        return HttpCall::request($headers, $body);
    }

    // With the argument stream WordPress writes the answer to a file.
    /** @return array<string, mixed> */
    private static function answer(mixed $response, array $arguments): array
    {
        if (\is_a($response, 'WP_Error')) {
            return HttpCall::noAnswer($response->get_error_message());
        }

        if (!\is_array($response) || !($arguments['blocking'] ?? true)) {
            return [];
        }

        $headers = $response['headers'] ?? null;
        $reason = $response['response']['message'] ?? null;

        if ($arguments['stream'] ?? false) {
            $file = $arguments['filename'] ?? null;
            $bytes = \is_string($file) ? @\filesize($file) : false;

            return HttpCall::streamedAnswer($headers, $bytes === false ? null : $bytes, $reason);
        }

        return HttpCall::answer($headers, $response['body'] ?? null, $reason);
    }

    // Action Scheduler gives only the id. Its store reads the action with a query. That query
    // runs inside Nexus. So Nexus does not catch it.
    /** @return array{0: string, 1: ?string} */
    private static function action(int|string $id): array
    {
        $fallback = ["action {$id}", null];

        if (!\class_exists('ActionScheduler', false)) {
            return $fallback;
        }

        try {
            $action = \ActionScheduler::store()->fetch_action($id);
            $hook = $action->get_hook();
            $group = $action->get_group();
        } catch (\Throwable) {
            return $fallback;
        }

        if (!\is_string($hook) || $hook === '') {
            return $fallback;
        }

        return [$hook, \is_string($group) && $group !== '' ? $group : null];
    }
}
