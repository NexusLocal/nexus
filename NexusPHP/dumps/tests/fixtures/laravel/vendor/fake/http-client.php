<?php

declare(strict_types=1);

// The parts of the HTTP client of Laravel, of Guzzle and of PSR-7 that Nexus uses, with the same
// names, properties and order of events.

namespace Psr\Http\Message {
    interface StreamInterface
    {
        public function getSize(): ?int;

        public function tell(): int;

        public function eof(): bool;

        public function isSeekable(): bool;

        public function seek(int $offset, int $whence = SEEK_SET): void;

        public function rewind(): void;

        public function isReadable(): bool;

        public function read(int $length): string;

        public function getContents(): string;
    }

    interface MessageInterface
    {
        public function getHeaders(): array;

        public function getBody(): StreamInterface;
    }

    interface RequestInterface extends MessageInterface
    {
        public function getMethod(): string;

        public function getUri(): string;
    }

    interface ResponseInterface extends MessageInterface
    {
        public function getStatusCode(): int;

        public function getReasonPhrase(): string;
    }
}

namespace GuzzleHttp\Psr7 {
    use Psr\Http\Message\RequestInterface;
    use Psr\Http\Message\ResponseInterface;
    use Psr\Http\Message\StreamInterface;

    // The body of a streamed answer cannot go back to its start and has no size.
    final class Stream implements StreamInterface
    {
        private $resource;

        public function __construct(string $contents, private readonly bool $isStreamed = false, private readonly bool $isReadable = true)
        {
            $this->resource = fopen('php://temp', 'w+');
            fwrite($this->resource, $contents);
            rewind($this->resource);
        }

        public function getSize(): ?int
        {
            return $this->isStreamed ? null : fstat($this->resource)['size'];
        }

        public function tell(): int
        {
            return ftell($this->resource);
        }

        public function eof(): bool
        {
            return feof($this->resource);
        }

        public function isSeekable(): bool
        {
            return !$this->isStreamed;
        }

        public function seek(int $offset, int $whence = SEEK_SET): void
        {
            if ($this->isStreamed) {
                throw new \RuntimeException('Stream is not seekable');
            }

            fseek($this->resource, $offset, $whence);
        }

        public function rewind(): void
        {
            $this->seek(0);
        }

        public function isReadable(): bool
        {
            return $this->isReadable;
        }

        // A read can give less than the application asks for.
        public function read(int $length): string
        {
            if (!$this->isReadable) {
                throw new \RuntimeException('Cannot read from non-readable stream');
            }

            return fread($this->resource, min($length, 50_000));
        }

        public function getContents(): string
        {
            return stream_get_contents($this->resource);
        }
    }

    final class Request implements RequestInterface
    {
        private readonly StreamInterface $body;

        public function __construct(private readonly string $method, private readonly string $uri, private readonly array $headers = [], string|StreamInterface $body = '')
        {
            $this->body = is_string($body) ? new Stream($body) : $body;
        }

        public function getMethod(): string
        {
            return $this->method;
        }

        public function getUri(): string
        {
            return $this->uri;
        }

        public function getHeaders(): array
        {
            return $this->headers;
        }

        public function getBody(): StreamInterface
        {
            return $this->body;
        }
    }

    final class Response implements ResponseInterface
    {
        private readonly StreamInterface $body;

        public function __construct(private readonly int $status, private readonly array $headers = [], string|StreamInterface $body = '', private readonly string $reason = '')
        {
            $this->body = is_string($body) ? new Stream($body) : $body;
        }

        public function getStatusCode(): int
        {
            return $this->status;
        }

        public function getReasonPhrase(): string
        {
            return $this->reason;
        }

        public function getHeaders(): array
        {
            return $this->headers;
        }

        public function getBody(): StreamInterface
        {
            return $this->body;
        }
    }
}

namespace Illuminate\Http\Client {
    use GuzzleHttp\TransferStats;
    use Illuminate\Events\Dispatcher;
    use Illuminate\Http\Client\Events\ConnectionFailed;
    use Illuminate\Http\Client\Events\RequestSending;
    use Illuminate\Http\Client\Events\ResponseReceived;
    use Psr\Http\Message\RequestInterface;
    use Psr\Http\Message\ResponseInterface;

    // Each event has a new object of this class with the same PSR request.
    final class Request
    {
        public function __construct(private readonly RequestInterface $request)
        {
        }

        public function toPsrRequest(): RequestInterface
        {
            return $this->request;
        }
    }

    final class Response
    {
        public ?TransferStats $transferStats = null;

        public function __construct(private readonly ResponseInterface $response)
        {
        }

        public function toPsrResponse(): ResponseInterface
        {
            return $this->response;
        }
    }

    // No request leaves the Mac. The test gives the answer. Null is a failed connection of Laravel
    // 10, which has no exception.
    final class Factory
    {
        public function __construct(private readonly Dispatcher $events)
        {
        }

        public function send(RequestInterface $request, ResponseInterface|\Throwable|null $answer): void
        {
            $this->start($request, $answer)();
        }

        // As a call of a pool: the request goes out now and its answer comes later.
        public function start(RequestInterface $request, ResponseInterface|\Throwable|null $answer): \Closure
        {
            $this->events->dispatch(new RequestSending(new Request($request)));

            return function () use ($request, $answer): void {
                $this->events->dispatch($answer instanceof ResponseInterface
                    ? new ResponseReceived(new Request($request), new Response($answer))
                    : new ConnectionFailed(new Request($request), $answer));
            };
        }

        public function client(?\Closure $beforeSending = null): PendingRequest
        {
            return new PendingRequest($this->events, $beforeSending);
        }
    }

    // One client with the methods that are in the trace of its events. The event of the start holds
    // the request before the callback of the site. The other events hold the request that went out.
    final class PendingRequest
    {
        protected bool $async = false;
        protected ?TransferStats $transferStats = null;
        private ?RequestInterface $request = null;

        public function __construct(private readonly Dispatcher $events, private readonly ?\Closure $beforeSending)
        {
        }

        // The later requests are redirects. False is a call that ends without an event. held is the
        // answer that the exception of such a call holds, and error is the number of its cURL error. A
        // call without an event and without held stops before Guzzle makes its statistics.
        /** @param list<RequestInterface> $requests */
        public function send(array $requests, ResponseInterface|\Throwable|false $answer, ?ResponseInterface $held = null, int $error = 0): void
        {
            $options = ['on_stats' => function (TransferStats $statistics): void {
                $this->transferStats = $statistics;
            }];

            foreach ($requests as $request) {
                $sent = $this->runBeforeSendingCallbacks($request, $options);

                if ($answer !== false || $held !== null) {
                    $options['on_stats'](new TransferStats($sent, $answer instanceof ResponseInterface ? $answer : $held, 0.25, $error));
                }
            }

            if ($answer instanceof ResponseInterface) {
                $response = new Response($answer);
                $response->transferStats = $this->transferStats;
                $this->dispatchResponseReceivedEvent($response);
            }

            if ($answer instanceof \Throwable) {
                $this->dispatchConnectionFailedEvent(new Request($this->transferStats->getRequest()), $answer);
            }
        }

        private function runBeforeSendingCallbacks(RequestInterface $request, array $options): RequestInterface
        {
            $this->request = $request;
            $this->events->dispatch(new RequestSending(new Request($request)));

            return $this->beforeSending === null ? $request : ($this->beforeSending)($request);
        }

        private function dispatchResponseReceivedEvent(Response $response): void
        {
            $this->events->dispatch(new ResponseReceived(new Request($this->request), $response));
        }

        private function dispatchConnectionFailedEvent(Request $request, \Throwable $exception): void
        {
            $this->events->dispatch(new ConnectionFailed($request, $exception));
        }
    }
}

namespace GuzzleHttp {
    use Psr\Http\Message\RequestInterface;
    use Psr\Http\Message\ResponseInterface;

    final class TransferStats
    {
        public function __construct(private readonly RequestInterface $request, private readonly ?ResponseInterface $response, private readonly ?float $transferTime, private readonly mixed $handlerErrorData)
        {
        }

        public function getRequest(): RequestInterface
        {
            return $this->request;
        }

        public function getResponse(): ?ResponseInterface
        {
            return $this->response;
        }

        public function getTransferTime(): ?float
        {
            return $this->transferTime;
        }

        public function getHandlerErrorData(): mixed
        {
            return $this->handlerErrorData;
        }
    }
}

namespace Illuminate\Http\Client\Events {
    use Illuminate\Http\Client\Request;
    use Illuminate\Http\Client\Response;

    final class RequestSending
    {
        public function __construct(public Request $request)
        {
        }
    }

    final class ResponseReceived
    {
        public function __construct(public Request $request, public Response $response)
        {
        }
    }

    final class ConnectionFailed
    {
        public \Throwable $exception;

        public function __construct(public Request $request, ?\Throwable $exception)
        {
            if ($exception !== null) {
                $this->exception = $exception;
            }
        }
    }
}
