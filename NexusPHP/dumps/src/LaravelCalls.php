<?php

declare(strict_types=1);

namespace Nexus\Dumps;

use Psr\Http\Message\RequestInterface;
use Psr\Http\Message\ResponseInterface;

/*
 * The listeners for the events of the HTTP client of Laravel, Laravel 10 to 13. Laravel sends the
 * event of the start for each redirect again and the event of the end only one time. It sends no
 * event at the end of some calls, for example after too many redirects.
 */
final class LaravelCalls
{
    // The trace at the start of a call has this method of the client with the options of the call.
    private const START_METHOD = 'runBeforeSendingCallbacks';
    private const END_METHODS = ['dispatchResponseReceivedEvent', 'dispatchConnectionFailedEvent'];

    // A command that runs for a long time keeps only the newest calls without an end.
    private const MAX_OPEN_CALLS = 1000;

    // The calls without an end, the newest last. The key is the object id of the last PSR request of
    // the call. Laravel gives the same object in the event of the end, also in a pool.
    /** @var array<int, OpenCall> */
    private static array $open = [];

    public static function calling(object $event): void
    {
        $request = self::psrRequest($event->request ?? null);
        $catcher = Catcher::instance();

        if ($request === null || LaravelEvents::isWorkerPoll($catcher)) {
            return;
        }

        [$client, $attempt] = self::origin();
        $call = self::newest(static fn (OpenCall $open): bool => $attempt !== null && $open->attempt === $attempt);

        if ($call === null) {
            $catcher->watchEnd();
            $call = new OpenCall(HttpCall::start(), $request, $client, $attempt);
        }

        unset(self::$open[\spl_object_id($call->last)]);
        $call->last = $request;
        self::$open[\spl_object_id($request)] = $call;
        self::$open = \array_slice(self::$open, -self::MAX_OPEN_CALLS, null, true);
    }

    public static function called(object $event): void
    {
        $end = \microtime(true);
        $response = $event->response ?? null;
        $answer = \is_object($response) && \method_exists($response, 'toPsrResponse') ? $response->toPsrResponse() : null;

        if (!$answer instanceof ResponseInterface) {
            return;
        }

        self::end($event, $end, (string) $answer->getStatusCode(), self::sentRequest($response), static fn (): array => HttpCall::answer($answer->getHeaders(), $answer->getBody(), $answer->getReasonPhrase()));
    }

    // The event of Laravel 10 has no exception.
    public static function callFailed(object $event): void
    {
        $end = \microtime(true);
        $exception = $event->exception ?? null;

        self::end($event, $end, HttpCall::NO_ANSWER, null, static fn (): array => HttpCall::noAnswer($exception instanceof \Throwable ? $exception->getMessage() : null));
    }

    // Laravel sent no end for these calls, or PHP stopped before it. Nexus does not know when they
    // ended. So they have no duration.
    public static function endOpenCalls(): void
    {
        $open = self::$open;
        self::$open = [];

        foreach ($open as $call) {
            self::send($call, null, HttpCall::NO_ANSWER, $call->last, static fn (): array => []);
        }
    }

    /** @param \Closure(): array<string, mixed> $answer */
    private static function end(object $event, float $end, string $outcome, ?RequestInterface $sent, \Closure $answer): void
    {
        $request = self::psrRequest($event->request ?? null);

        if ($request === null || LaravelEvents::isWorkerPoll(Catcher::instance())) {
            return;
        }

        $call = self::$open[\spl_object_id($request)] ?? null;

        // A callback of the site can replace the request after the event of the start.
        if ($call === null) {
            $client = self::client();
            $call = self::newest(static fn (OpenCall $open): bool => $client !== null && $open->client === $client);
        }

        if ($call !== null) {
            unset(self::$open[\spl_object_id($call->last)]);
        }

        self::send($call, $end, $outcome, $sent ?? $request, $answer);
    }

    // A redirected call shows its first request, because the site made that one. Another call shows
    // the request that went out.
    /** @param \Closure(): array<string, mixed> $answer */
    private static function send(?OpenCall $call, ?float $end, string $outcome, RequestInterface $sent, \Closure $answer): void
    {
        $isRedirected = $call !== null && $call->isRedirected();
        $request = $isRedirected ? $call->first : $sent;

        Catcher::instance()->entry('http', static fn (): array => HttpCall::fields($call?->start, $end, $request->getMethod(), (string) $request->getUri(), $outcome, [
            ...HttpCall::request($request->getHeaders(), $request->getBody()),
            ...$answer(),
            'finalAddress' => $isRedirected ? HttpCall::address((string) $sent->getUri()) : null,
        ]));
    }

    /** @param \Closure(OpenCall): bool $matches */
    private static function newest(\Closure $matches): ?OpenCall
    {
        foreach (\array_reverse(self::$open) as $call) {
            if ($matches($call)) {
                return $call;
            }
        }

        return null;
    }

    // Laravel makes the closure on_stats for each attempt of a call. Guzzle gives the options to each
    // redirect. So the closure tells which requests belong together.
    /** @return array{0: ?object, 1: ?object} */
    private static function origin(): array
    {
        foreach (\debug_backtrace(\DEBUG_BACKTRACE_PROVIDE_OBJECT, Source::FRAMES) as $frame) {
            if ($frame['function'] !== self::START_METHOD) {
                continue;
            }

            $options = $frame['args'][1] ?? null;
            $attempt = \is_array($options) ? $options['on_stats'] ?? null : null;

            return [$frame['object'] ?? null, \is_object($attempt) ? $attempt : null];
        }

        return [null, null];
    }

    private static function client(): ?object
    {
        foreach (\debug_backtrace(\DEBUG_BACKTRACE_IGNORE_ARGS | \DEBUG_BACKTRACE_PROVIDE_OBJECT, Source::FRAMES) as $frame) {
            if (\in_array($frame['function'], self::END_METHODS, true)) {
                return $frame['object'] ?? null;
            }
        }

        return null;
    }

    private static function psrRequest(mixed $request): ?RequestInterface
    {
        $psrRequest = \is_object($request) && \method_exists($request, 'toPsrRequest') ? $request->toPsrRequest() : null;

        return $psrRequest instanceof RequestInterface ? $psrRequest : null;
    }

    // The statistics of Guzzle hold the request that went out, with the changes of each callback of the
    // site. An answer of Http::fake() has none.
    private static function sentRequest(object $response): ?RequestInterface
    {
        $statistics = $response->transferStats ?? null;
        $request = \is_object($statistics) && \method_exists($statistics, 'getRequest') ? $statistics->getRequest() : null;

        return $request instanceof RequestInterface ? $request : null;
    }
}
