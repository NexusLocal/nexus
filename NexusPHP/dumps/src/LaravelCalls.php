<?php

declare(strict_types=1);

namespace Nexus\Dumps;

use GuzzleHttp\TransferStats;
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
    private const MAX_NESTED_CALLS = 10;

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
            self::settleEndedCalls($client);
            $catcher->watchEnd();
            $isAwaited = $client !== null && self::property($client, 'async') !== true;
            $call = new OpenCall(HttpCall::start(), $request, $client, $attempt, $isAwaited);
        }

        unset(self::$open[\spl_object_id($call->last)]);
        $call->last = $request;
        $call->earlierStatistics = self::statisticsOf($client);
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

        self::end($event, $end, self::sentRequest($response), $answer);
    }

    // The event of Laravel 10 has no exception.
    public static function callFailed(object $event): void
    {
        $end = \microtime(true);
        $exception = $event->exception ?? null;

        self::end($event, $end, null, $exception instanceof \Throwable ? $exception->getMessage() : null);
    }

    public static function endOpenCalls(): void
    {
        foreach (self::$open as $call) {
            self::settle($call);
        }
    }

    // A client waits for each call, unless it is asynchronous. So when it starts a new call, its
    // earlier call ended without an event. The calls of other clients are open at the same time only
    // when a call starts inside another call. So a command that runs for a long time keeps few of them,
    // because each one holds its whole answer.
    private static function settleEndedCalls(?object $client): void
    {
        $waiting = \array_filter(self::$open, static fn (OpenCall $call): bool => $call->isAwaited);
        $newest = \array_slice($waiting, -self::MAX_NESTED_CALLS, null, true);

        foreach ($waiting as $key => $call) {
            if ($call->client === $client || !isset($newest[$key])) {
                self::settle($call);
            }
        }
    }

    // Laravel sent no end for this call, or PHP stopped before it. Laravel sends none when an
    // exception holds the answer, for example with the option http_errors. The client then still has the
    // statistics of the call.
    private static function settle(OpenCall $call): void
    {
        unset(self::$open[\spl_object_id($call->last)]);

        $statistics = self::statistics($call);
        $answer = $statistics?->getResponse();
        $error = $statistics?->getHandlerErrorData();
        $seconds = $call->isRedirected() ? null : $statistics?->getTransferTime();
        $end = $seconds === null ? null : $call->start['time'] + $seconds;

        if ($answer instanceof ResponseInterface && !$error && \intdiv($answer->getStatusCode(), 100) !== 3) {
            self::send($call, $end, $statistics->getRequest(), $answer);

            return;
        }

        $message = \is_int($error) && $error > 0 && \function_exists('curl_strerror') ? \curl_strerror($error) : null;

        self::send($call, $end, $call->last, $message);
    }

    // The statistics of the client belong to its last request. Only Guzzle makes them, so an answer of
    // Http::fake() has none.
    private static function statistics(OpenCall $call): ?TransferStats
    {
        $statistics = self::statisticsOf($call->client);

        if ($statistics === null || $statistics === $call->earlierStatistics) {
            return null;
        }

        $request = $statistics->getRequest();
        $isOfCall = $request->getMethod() === $call->last->getMethod() && (string) $request->getUri() === (string) $call->last->getUri();

        return $isOfCall ? $statistics : null;
    }

    private static function statisticsOf(?object $client): ?TransferStats
    {
        $statistics = $client === null ? null : self::property($client, 'transferStats');

        return $statistics instanceof TransferStats ? $statistics : null;
    }

    private static function property(object $client, string $name): mixed
    {
        return \Closure::bind(static fn (): mixed => $client->{$name} ?? null, null, $client)();
    }

    // The answer is the message of the error, or null, when no answer came.
    private static function end(object $event, float $end, ?RequestInterface $sent, ResponseInterface|string|null $answer): void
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

        self::send($call, $end, $sent ?? $request, $answer);
    }

    // A redirected call shows its first request, because the site made that one. Another call shows
    // the request that went out.
    private static function send(?OpenCall $call, ?float $end, RequestInterface $sent, ResponseInterface|string|null $answer): void
    {
        $isRedirected = $call !== null && $call->isRedirected();
        $request = $isRedirected ? $call->first : $sent;

        Catcher::instance()->entry('http', static function () use ($call, $end, $sent, $answer, $isRedirected, $request): array {
            $hasAnswer = $answer instanceof ResponseInterface;

            return HttpCall::fields($call?->start, $end, $request->getMethod(), (string) $request->getUri(), $hasAnswer ? (string) $answer->getStatusCode() : HttpCall::NO_ANSWER, [
                ...HttpCall::request($request->getHeaders(), $request->getBody()),
                ...($hasAnswer ? HttpCall::answer($answer->getHeaders(), $answer->getBody(), $answer->getReasonPhrase()) : HttpCall::noAnswer($answer)),
                'finalAddress' => $isRedirected ? HttpCall::address((string) $sent->getUri()) : null,
            ]);
        });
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

        return $statistics instanceof TransferStats ? $statistics->getRequest() : null;
    }
}
