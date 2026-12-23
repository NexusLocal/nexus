<?php

declare(strict_types=1);

namespace Nexus\Dumps;

use Psr\Http\Message\StreamInterface;

/*
 * One HTTP call to another server as an entry of the wire format. Nexus hides the secrets of its
 * address, its headers and its bodies here. So they never leave PHP.
 */
final class HttpCall
{
    public const NO_ANSWER = 'no answer';
    public const NOT_AWAITED = 'not awaited';

    // Nexus hides the secrets first and cuts the body after that. A hidden value can be shorter than
    // the real value. So Nexus reads more of a body than it keeps. The page waits for the search. So
    // Nexus reads the most only when the first read leaves too little text.
    public const READ_BYTES = 1024 * 1024;
    private const FIRST_READ_BYTES = 128 * 1024;

    private const HIDDEN = '<hidden>';
    private const HIDDEN_HEADERS = ['cookie', 'set-cookie'];

    // A name is secret when it ends with an ending, is a word or holds a part. Most bodies hold none of
    // them. The search then stops at MAY_HOLD_SECRET.
    private const SECRET_ENDINGS = 'key|pass|pwd';
    private const SECRET_WORDS = 'sig|jwt';
    private const SECRET_PARTS = 'secret|password|passwd|passphrase|signature|token|credential|authorization';
    private const SECRET_NAME = '/(?:'.self::SECRET_ENDINGS.')\z|\A(?:'.self::SECRET_WORDS.')\z|'.self::SECRET_PARTS.'/i';
    private const MAY_HOLD_SECRET = '/'.self::SECRET_ENDINGS.'|'.self::SECRET_WORDS.'|'.self::SECRET_PARTS.'/i';

    // An API gives the next page of a list with such a name. Its value is no secret, and it tells the
    // calls of the pages apart.
    private const PAGE_NAME = '/\A(?:next|prev|previous)?[_-]?(?:page|next|prev|previous|continuation|cursor|sync)[_-]?token\z/i';

    public const FORM ='application/x-www-form-urlencoded';
    private const TEXT_TYPES = '~\A\s*text/|json|xml|javascript|x-www-form-urlencoded~i';

    // Compressed data and images almost always hold one of these characters. Text never holds them.
    private const NOT_IN_TEXT = '/[\x00-\x08\x0E-\x1A\x1C-\x1F]/';

    // A text of a JSON body. The read can end inside a text. That text then has no end quote.
    private const JSON_TEXT = '"([^"\\\\]*+(?:\\\\.[^"\\\\]*+)*+)(?:"|\\\\?+\z)';
    private const JSON_NUMBER = '-?+\d[\d.eE+-]*+';

    // A comment, a CDATA section, a tag and a text of XML or HTML. The read can end inside each of them.
    private const XML_PART = '~<!--.*?(?:-->|\z)|<!\[CDATA\[.*?(?:\]\]>|\z)|<(/?+)([\w.:-]++)((?:"[^"]*+(?:"|\z)|\'[^\']*+(?:\'|\z)|[^<>"\'])*+)(?:>|\z)|[^<]++~s';

    // HTML does not need the quotes of a value.
    private const XML_ATTRIBUTE = '~([\w.:-]++)(\s*+=\s*+)("[^"]*+(?:"|\z)|\'[^\']*+(?:\'|\z)|[^\s"\'<>]++)~';

    // Each level of XML in XML needs a search of its own.
    private const MAX_XML_LEVEL = 3;

    // <input name="api_key" value="..."> and <add key="ApiKey" value="..."/> give the name of a value in
    // one attribute and the value in another.
    private const LABELS = ['name', 'key', 'id', 'property'];
    private const LABELLED = ['value', 'content'];

    // Two addresses can differ only in a hidden value. The salt makes a mark that tells them apart and
    // does not lead back to the value.
    private static ?string $salt = null;

    // The start of a call comes from another event than its end. A parallel call ends in another
    // place of the code. So the start also keeps the source. The time comes after the trace. So the
    // trace is no part of the time of the call.
    /** @return array{file: ?string, line: ?int, time: float} */
    public static function start(): array
    {
        return [...Source::here(), 'time' => \microtime(true)];
    }

    // A call without a known start has the time and the source of its end, and no duration. A call
    // without a known end has no duration too.
    /**
     * @param array{file: ?string, line: ?int, time: float}|null $start
     * @param array<string, mixed> $data The keys of request() and the keys of the answer.
     * @return array<string, mixed>
     */
    public static function fields(?array $start, ?float $end, string $method, string $address, ?string $outcome, array $data): array
    {
        $hasDuration = $start !== null && $end !== null && $outcome !== self::NOT_AWAITED;
        $shown = self::address($address);

        return [
            ...($start ?? ['time' => $end]),
            'label' => \strtoupper($method),
            'text' => $shown,
            'ms' => $hasDuration ? \round(\max(0.0, $end - $start['time']) * 1000, 3) : null,
            'detail' => $outcome,
            'ref' => $shown === $address ? null : self::mark($address),
            'tree' => self::json($data),
        ];
    }

    private static function mark(string $address): string
    {
        self::$salt ??= \random_bytes(16);

        return \substr(\hash_hmac('sha256', $address, self::$salt), 0, 12);
    }

    /** @return array<string, mixed> */
    public static function request(mixed $headers, mixed $body): array
    {
        $kept = self::body($body, self::header($headers, 'Content-Type') ?? '');

        return [
            'requestHeaders' => self::headers($headers),
            'requestBody' => $kept['body'],
            'requestType' => $kept['type'],
            'requestBytes' => $kept['bytes'],
            'requestCut' => $kept['cut'],
        ];
    }

    /** @return array<string, mixed> */
    public static function answer(mixed $headers, mixed $body, mixed $reason): array
    {
        if ($body instanceof StreamInterface && !self::canReadAgain($body)) {
            return self::streamedAnswer($headers, self::contentLength($headers), $reason);
        }

        return [
            'reason' => self::text($reason),
            ...self::body($body, self::header($headers, 'Content-Type') ?? ''),
            'streamed' => false,
        ];
    }

    /** @return array<string, mixed> */
    public static function streamedAnswer(mixed $headers, ?int $bytes, mixed $reason): array
    {
        return [
            'reason' => self::text($reason),
            'type' => self::mediaType(self::header($headers, 'Content-Type') ?? ''),
            'bytes' => $bytes,
            'streamed' => true,
        ];
    }

    // The message of a failed connection can hold the address of the call.
    /** @return array<string, mixed> */
    public static function noAnswer(mixed $error): array
    {
        $message = self::text($error);

        return ['error' => $message === null ? null : self::withoutSecretsInAddresses($message)];
    }

    // The user and the password before the @ and the secrets of the query are hidden, because a token
    // can stand in the place of the user. The rest stays as it is.
    public static function address(string $address): string
    {
        [$page, $fragment] = \explode('#', $address, 2) + [1 => null];
        [$place, $query] = \explode('?', $page, 2) + [1 => null];

        $place = \preg_replace('~\A([^:/]++://)[^/]*@~', '${1}'.self::HIDDEN.'@', $place) ?? self::HIDDEN;

        if ($query !== null) {
            $place .= '?'.(self::withoutSecretPairs($query) ?? self::HIDDEN);
        }

        if ($fragment !== null) {
            $place .= '#'.(self::withoutSecretPairs($fragment) ?? self::HIDDEN);
        }

        return $place;
    }

    // A limit such as max_tokens is no secret.
    public static function isSecret(string $name): bool
    {
        if (\str_ends_with(\strtolower($name), 'tokens') || \preg_match(self::PAGE_NAME, $name) === 1) {
            return false;
        }

        return \preg_match(self::SECRET_NAME, $name) === 1;
    }

    // A header with more values gives one pair for each value. A hidden header gives one pair.
    /** @return list<array{0: string, 1: ?string}> */
    private static function headers(mixed $headers): array
    {
        $pairs = [];

        foreach (\is_iterable($headers) ? $headers : [] as $name => $values) {
            $name = (string) $name;

            if (\in_array(\strtolower($name), self::HIDDEN_HEADERS, true) || self::isSecret($name)) {
                $pairs[] = [$name, null];

                continue;
            }

            foreach (\is_array($values) ? $values : [$values] as $value) {
                if (\is_scalar($value) || $value instanceof \Stringable) {
                    $pairs[] = [$name, self::withoutSecretsInAddresses((string) $value)];
                }
            }
        }

        return $pairs;
    }

    public static function header(mixed $headers, string $wanted): ?string
    {
        foreach (\is_iterable($headers) ? $headers : [] as $name => $values) {
            if (\strcasecmp((string) $name, $wanted) !== 0) {
                continue;
            }

            $value = \is_array($values) ? \reset($values) : $values;

            return \is_scalar($value) ? (string) $value : null;
        }

        return null;
    }

    private static function contentLength(mixed $headers): ?int
    {
        $length = self::header($headers, 'Content-Length') ?? '';

        return \ctype_digit($length) ? (int) $length : null;
    }

    private static function mediaType(string $contentType): ?string
    {
        return self::text(\strtolower(\trim(\explode(';', $contentType, 2)[0])));
    }

    private static function text(mixed $value): ?string
    {
        return \is_string($value) && $value !== '' ? $value : null;
    }

    // A body that is no text and a body that Nexus cannot search keep only their type and size. A
    // multipart body can hold the files of an upload.
    /** @return array{body: ?string, type: ?string, bytes: ?int, cut: bool} */
    private static function body(mixed $body, string $contentType): array
    {
        $type = self::mediaType($contentType);
        $bytes = null;
        $text = null;
        $isWhole = true;

        try {
            $bytes = self::size($body);

            if ($bytes > 0 && !\str_starts_with((string) $type, 'multipart/')) {
                foreach ([self::FIRST_READ_BYTES, self::READ_BYTES] as $limit) {
                    $start = self::startOf($body, $limit);
                    $isWhole = \strlen($start) >= $bytes;
                    $text = self::withoutSecretsInBody(self::utf8($isWhole ? $start : self::wholeCharacters($start), $contentType), $type);

                    if ($isWhole || $text === null || \strlen($text) >= Renderer::TEXT_BYTES) {
                        break;
                    }
                }
            }
        } catch (\Throwable) {
            // An application can close the stream of a body before the call ends.
        }

        if ($text === null) {
            return ['body' => null, 'type' => $type, 'bytes' => $bytes, 'cut' => false];
        }

        [$kept, $isCut] = Renderer::cut($text);

        return ['body' => $kept, 'type' => $type, 'bytes' => $bytes, 'cut' => $isCut || !$isWhole];
    }

    private static function size(mixed $body): ?int
    {
        return match (true) {
            \is_string($body) => \strlen($body),
            $body instanceof StreamInterface => $body->getSize(),
            default => null,
        };
    }

    // A read of a stream that cannot go back takes its text away from the application. The rest of a
    // stream without a size can still be on its way. So Nexus reads neither of them.
    private static function canReadAgain(StreamInterface $stream): bool
    {
        return $stream->isSeekable() && $stream->getSize() !== null;
    }

    // The application finds the stream at the position where it left it.
    private static function startOf(mixed $body, int $limit): string
    {
        if (\is_string($body)) {
            return \substr($body, 0, $limit);
        }

        if (!self::canReadAgain($body) || !$body->isReadable()) {
            return '';
        }

        $position = $body->tell();
        $start = '';

        try {
            $body->rewind();

            while (\strlen($start) < $limit && !$body->eof()) {
                $part = $body->read($limit - \strlen($start));

                if ($part === '') {
                    break;
                }

                $start .= $part;
            }
        } finally {
            $body->seek($position);
        }

        return $start;
    }

    // The limit of the read can cut the last character.
    private static function wholeCharacters(string $text): string
    {
        return \mb_strcut($text, 0, \max(0, \strlen($text) - 1), 'UTF-8');
    }

    // The body as UTF-8, or null when it is no text. Text in another encoding has a type that says
    // so. A character that is not valid becomes a question mark.
    private static function utf8(string $bytes, string $contentType): ?string
    {
        if (\preg_match('//u', $bytes) === 1) {
            return \str_contains($bytes, "\0") ? null : self::text($bytes);
        }

        if (\preg_match(self::TEXT_TYPES, $contentType) !== 1 || \preg_match(self::NOT_IN_TEXT, $bytes) === 1) {
            return null;
        }

        $encoding = \preg_match('/charset\s*=\s*["\']?([\w.:-]+)/i', $contentType, $match) === 1 ? $match[1] : 'UTF-8';

        try {
            return \mb_convert_encoding($bytes, 'UTF-8', $encoding);
        } catch (\ValueError) {
            return \mb_convert_encoding($bytes, 'UTF-8', 'UTF-8');
        }
    }

    // A server can send JSON, XML or a form with another type. So the text itself also decides. A page
    // can hold JSON in a script. So the search for JSON also runs on XML and on other text. Null when
    // the search fails.
    private static function withoutSecretsInBody(?string $text, ?string $type): ?string
    {
        if ($text === null || \preg_match(self::MAY_HOLD_SECRET, $text) === 0) {
            return $text;
        }

        if (self::isForm($text, $type)) {
            return self::withoutSecretPairs($text);
        }

        $text = \preg_match('/\A(?:\x{FEFF}|\s)*+</u', $text) === 1 ? self::withoutSecretsInXml($text) : $text;

        return $text === null ? null : self::withoutSecretsInJson($text);
    }

    private static function isForm(string $text, ?string $type): bool
    {
        if (self::startsAsJson($text)) {
            return false;
        }

        return $type === self::FORM || \preg_match('/\A[^\s=&<>"{}]++=[^\s<>"{}]*+\s*+\z/', $text) === 1;
    }

    private static function startsAsJson(string $text): bool
    {
        return \preg_match('/\A(?:\s|\\\\[nrt])*+[{\[]/', $text) === 1;
    }

    // The pairs of a query or of a form.
    private static function withoutSecretPairs(string $pairs): ?string
    {
        return \preg_replace_callback(
            '/(?<![^&])([^=&]*+)=[^&]*+/',
            static fn (array $match): string => self::hasSecretPart($match[1]) ? "{$match[1]}=".self::HIDDEN : $match[0],
            $pairs,
        );
    }

    // The names login[api_key], api_key[0] and api_key[live] each have a secret part.
    private static function hasSecretPart(string $name): bool
    {
        foreach (\preg_split('/[\[\]]++/', \urldecode($name)) ?: [] as $part) {
            if (self::isSecret($part)) {
                return true;
            }
        }

        return false;
    }

    // The search goes from text to text. So a quote inside a text never starts a name. A list or an
    // object with a secret name hides each text and each number in it, at every depth. A hidden number
    // becomes a text. So the JSON stays valid.
    private static function withoutSecretsInJson(string $json): ?string
    {
        $depth = 0;
        $hiddenDepth = null;
        $isSecret = false;

        return \preg_replace_callback(
            '~'.self::JSON_TEXT.'(\s*+:)?+|'.self::JSON_NUMBER.'|[\[{\]}]~s',
            static function (array $match) use (&$depth, &$hiddenDepth, &$isSecret): string {
                $part = $match[0];

                if (isset($match[2])) {
                    $isSecret = self::isSecret($match[1]);

                    return $part;
                }

                $isHidden = $isSecret || $hiddenDepth !== null;
                $isSecret = false;

                if ($part === '{' || $part === '[') {
                    ++$depth;
                    $hiddenDepth ??= $isHidden ? $depth : null;

                    return $part;
                }

                if ($part === '}' || $part === ']') {
                    $hiddenDepth = $hiddenDepth === $depth ? null : $hiddenDepth;
                    --$depth;

                    return $part;
                }

                if ($isHidden) {
                    return '"'.self::HIDDEN.'"';
                }

                return isset($match[1]) ? self::jsonText($part, $match[1]) : $part;
            },
            $json,
        );
    }

    // An element with a secret name hides each text and each attribute in it, at every depth. A label
    // with a secret name hides only the text after its tag, because HTML does not close each tag. The
    // search fails when a text holds XML in XML too many times.
    private static function withoutSecretsInXml(string $xml, int $level = 0): ?string
    {
        if ($level > self::MAX_XML_LEVEL) {
            return null;
        }

        $secret = null;
        $depth = 0;
        $hasLabel = false;

        return \preg_replace_callback(
            self::XML_PART,
            static function (array $match) use (&$secret, &$depth, &$hasLabel, $level): string {
                $part = $match[0];

                if (!isset($match[2])) {
                    return $secret === null && !$hasLabel ? self::xmlText($part, $level + 1) : (\trim($part) === '' ? $part : self::HIDDEN);
                }

                [, $slash, $name, $attributes] = $match;
                $isSecret = $secret === null ? self::isSecret(self::localName($name)) : $name === $secret;
                $isHidden = $isSecret || $secret !== null;
                $hasLabel = self::hasSecretLabel($attributes);

                if ($isSecret && $slash === '' && !\str_ends_with($attributes, '/')) {
                    $secret = $name;
                    ++$depth;
                }

                if ($isSecret && $slash !== '' && $secret !== null) {
                    $secret = --$depth === 0 ? null : $secret;
                }

                return \str_replace($attributes, self::xmlAttributes($attributes, $isHidden, $hasLabel), $part);
            },
            $xml,
        );
    }

    private static function hasSecretLabel(string $attributes): bool
    {
        \preg_match_all(self::XML_ATTRIBUTE, $attributes, $matches, \PREG_SET_ORDER);

        foreach ($matches as [, $name, , $value]) {
            if (\in_array(\strtolower($name), self::LABELS, true) && self::hasSecretPart(\trim($value, '"\''))) {
                return true;
            }
        }

        return false;
    }

    // The name of a namespace is an address and no secret.
    private static function xmlAttributes(string $attributes, bool $isHidden, bool $hasLabel): string
    {
        return \preg_replace_callback(
            self::XML_ATTRIBUTE,
            static function (array $match) use ($isHidden, $hasLabel): string {
                [$attribute, $name, $sign] = $match;
                $isLabelled = $hasLabel && \in_array(\strtolower($name), self::LABELLED, true);
                $isInSecret = $isHidden && !\str_starts_with($name, 'xmlns');

                return $isInSecret || $isLabelled || self::isSecret(self::localName($name)) ? $name.$sign.'"'.self::HIDDEN.'"' : $attribute;
            },
            $attributes,
        ) ?? self::HIDDEN;
    }

    // A text can hold XML of its own, in a CDATA section or with &lt; for each <. When that search
    // fails the text is hidden.
    private static function xmlText(string $text, int $level): string
    {
        if (\str_starts_with($text, '<![CDATA[')) {
            $isClosed = \str_ends_with($text, ']]>');
            $inner = self::withoutSecretsInXml(\substr($text, 9, $isClosed ? -3 : null), $level);

            return $inner === null ? self::HIDDEN : '<![CDATA['.$inner.($isClosed ? ']]>' : '');
        }

        if (!\str_contains($text, '&lt;')) {
            return $text;
        }

        $xml = \html_entity_decode($text, \ENT_QUOTES | \ENT_XML1, 'UTF-8');
        $hidden = self::withoutSecretsInXml($xml, $level);

        if ($hidden === null) {
            return self::HIDDEN;
        }

        return $hidden === $xml ? $text : \htmlspecialchars($hidden, \ENT_NOQUOTES | \ENT_XML1, 'UTF-8');
    }

    // The name wsse:Password has the prefix of its namespace.
    private static function localName(string $name): string
    {
        return \substr((string) \strrchr(":{$name}", ':'), 1);
    }

    // A text can hold JSON of its own, for example the arguments of a tool of an AI service. It can hold
    // XML or a page too. When that search fails the text is hidden.
    private static function jsonText(string $value, string $text): string
    {
        $isXml = \preg_match('/\A(?:\s|\\\\[nrt])*+</', $text) === 1;

        if (!$isXml && (!\str_contains($text, '\\"') || !self::startsAsJson($text))) {
            return $value;
        }

        $inner = \json_decode("\"{$text}\"");
        $hidden = \is_string($inner) ? self::withoutSecretsInBody($inner, null) : null;

        if ($hidden === null) {
            return '"'.self::HIDDEN.'"';
        }

        return $hidden === $inner ? $value : (string) \json_encode($hidden, Catcher::JSON_FLAGS);
    }

    // The addresses in a header or in the message of an error.
    private static function withoutSecretsInAddresses(string $text): string
    {
        if (!\str_contains($text, '://')) {
            return $text;
        }

        return \preg_replace_callback(
            '~(?<![a-z0-9+.-])[a-z][a-z0-9+.-]*+://[^\s"\'<>]++~i',
            static fn (array $match): string => self::address($match[0]),
            $text,
        ) ?? self::HIDDEN;
    }

    // The wire format leaves out a key without a value.
    private static function json(array $data): ?string
    {
        $json = \json_encode(\array_filter($data, static fn (mixed $value): bool => $value !== null && $value !== []), Catcher::JSON_FLAGS);

        return $json === false ? null : $json;
    }
}
