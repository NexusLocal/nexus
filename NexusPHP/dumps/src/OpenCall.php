<?php

declare(strict_types=1);

namespace Nexus\Dumps;

use GuzzleHttp\TransferStats;
use Psr\Http\Message\RequestInterface;

/*
 * One call of the HTTP client of Laravel that waits for its answer. A redirect sends a new request
 * for the same call. So the call keeps its first and its last request.
 */
final class OpenCall
{
    public RequestInterface $last;

    // The client keeps the statistics of an earlier request until this request has its own.
    public ?TransferStats $earlierStatistics = null;

    /**
     * @param array{file: ?string, line: ?int, time: float} $start
     * @param ?object $client The object of Laravel that makes the call.
     * @param ?object $attempt An object that each request of the same call has.
     * @param bool $isAwaited The client starts no other call before this one ends.
     */
    public function __construct(
        public readonly array $start,
        public readonly RequestInterface $first,
        public readonly ?object $client,
        public readonly ?object $attempt,
        public readonly bool $isAwaited,
    ) {
        $this->last = $first;
    }

    public function isRedirected(): bool
    {
        return $this->first->getMethod() !== $this->last->getMethod() || (string) $this->first->getUri() !== (string) $this->last->getUri();
    }
}
