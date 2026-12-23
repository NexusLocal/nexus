<?php

declare(strict_types=1);

// The hooks of WP_Http::request() in the order of WordPress. No request leaves the Mac. The address
// chooses the answer.

final class WP_Error
{
    public function __construct(private readonly string $code, private readonly string $message)
    {
    }

    public function get_error_message(): string
    {
        return $this->message;
    }
}

function wp_remote_request(string $url, array $args = []): array|WP_Error
{
    $args += ['method' => 'GET', 'user-agent' => 'WordPress/9.9', 'blocking' => true, 'headers' => [], 'cookies' => [], 'body' => null, 'stream' => false, 'filename' => null];
    $args = apply_filters('http_request_args', $args, $url);
    $pre = apply_filters('pre_http_request', false, $args, $url);

    if ($pre !== false) {
        return $pre;
    }

    $response = wp_fake_answer($url, $args);
    do_action('http_api_debug', $response, 'response', 'Requests', $args, $url);

    return $response;
}

function wp_fake_answer(string $url, array $args): array|WP_Error
{
    if (str_contains($url, 'slow.example')) {
        exit;
    }

    if (str_contains($url, 'down.example')) {
        return new WP_Error('http_request_failed', 'cURL error 6: Could not resolve host: down.example');
    }

    if (!$args['blocking']) {
        return ['headers' => [], 'body' => '', 'response' => ['code' => false, 'message' => false], 'cookies' => [], 'filename' => null];
    }

    $body = '{"id":7,"token":"abc"}';

    if ($args['stream']) {
        file_put_contents($args['filename'], $body);
    }

    return [
        'headers' => new ArrayObject(['content-type' => 'application/json; charset=UTF-8', 'set-cookie' => ['a=1', 'b=2']]),
        'body' => $args['stream'] ? '' : $body,
        'response' => ['code' => 201, 'message' => 'Created'],
        'cookies' => [],
        'filename' => $args['filename'],
        'http_response' => new WP_HTTP_Requests_Response($url, str_contains($url, 'moved.example')),
    ];
}

final class WP_HTTP_Requests_Response
{
    public function __construct(private readonly string $url, private readonly bool $isRedirected)
    {
    }

    public function get_response_object(): object
    {
        return (object) ['url' => $this->isRedirected ? 'https://new.example/?token=abc' : $this->url, 'redirects' => $this->isRedirected ? 1 : 0];
    }
}
