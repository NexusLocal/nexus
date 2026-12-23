<?php

declare(strict_types=1);

namespace App;

use GuzzleHttp\Psr7\Request;
use GuzzleHttp\Psr7\Response;
use GuzzleHttp\Psr7\Stream;
use Illuminate\Foundation\Application;
use Illuminate\Http\Client\Factory;
use Illuminate\Queue\Jobs\SyncJob;
use Illuminate\Queue\Queue;

// The code of the site. Each query, log line, job and HTTP call starts here, outside vendor/.
final class Actions
{
    public static function run(Application $app, string $action): void
    {
        match ($action) {
            'queries' => self::queries($app),
            'many' => self::many($app),
            'logs' => self::logs($app),
            'loop' => self::loop($app),
            'jobs' => self::jobs($app),
            'fatal' => self::fatal(),
            'calls' => self::calls(new Factory($app->make('events'))),
            'stream' => self::stream(new Factory($app->make('events'))),
            'parallel' => self::parallel(new Factory($app->make('events'))),
            'manycalls' => self::manyCalls(new Factory($app->make('events'))),
            'redirects' => self::redirects(new Factory($app->make('events'))),
            'thrown' => self::thrown(new Factory($app->make('events'))),
            'manythrown' => self::manyThrown(new Factory($app->make('events'))),
            'changed' => self::changed(new Factory($app->make('events'))),
            'brokenend' => self::brokenEnd(new Factory($app->make('events'))),
            'stopped' =>self::stopped(new Factory($app->make('events'))),
            default => null,
        };
    }

    // The page shows no message. So the test sees only what Nexus sends.
    private static function fatal(): void
    {
        ini_set('display_errors', '0');
        nexus_function_that_does_not_exist();
    }

    private static function queries(Application $app): void
    {
        $db = $app->make('db');

        $db['mysql']->select('select * from `carts` where `user_id` = ? and `name` = ?', [7, "O'Hara"]);
        $db['legacy']->select("select * from `orders` where `note` = '?' and `id` = ? and `paid` = ?", [1042, true]);

        require dirname(__DIR__).'/storage/views/cart.php';
    }

    private static function many(Application $app): void
    {
        $mysql = $app->make('db')['mysql'];

        for ($number = 1; $number <= 520; ++$number) {
            $mysql->select('select * from `items` where `id` = ?', [$number]);
        }
    }

    private static function logs(Application $app): void
    {
        $log = $app->make('log');

        $log->error('Order 1042 has no invoice.', ['order' => 1042]);
        $log->channel('single')->warning('Low stock.');
    }

    private static function loop(Application $app): void
    {
        $log = $app->make('log');

        $log->error('outer', ['probe' => new LogProbe($log)]);
    }

    private static function jobs(Application $app): void
    {
        $queue = new Queue($app->make('events'));
        $mysql = $app->make('db')['mysql'];

        $queue->pushToRedis(new Jobs\SendOrderMail(), 'uuid-queued');
        $queue->pushToSync(new SyncJob('App\Jobs\Recalculate', 'sync', 'default', 'uuid-sync', 1, null, static function () use ($mysql): void {
            $mysql->select('select * from `totals`');
        }));

        try {
            $queue->pushToSync(new SyncJob('App\Jobs\Refund', 'sync', 'default', 'uuid-refund', 1, null, static function (): void {
                throw new \RuntimeException('The refund failed.');
            }));
        } catch (\RuntimeException) {
            // The page goes on, as a controller that catches the exception.
        }
    }

    private static function calls(Factory $http): void
    {
        $json = ['Content-Type' => ['application/json']];

        $http->send(new Request('post', 'https://payments.example/v2/payments?api_key=abc&page=2', ['Accept' => ['application/json'], 'Authorization' => ['Bearer abc'], ...$json], '{"amount":"10.00","card_token":"abc"}'), new Response(200, $json, '{"id":7}', 'OK'));
        $http->send(new Request('GET', 'https://stock.example/items'), new Response(500, ['Content-Type' => ['text/html; charset=UTF-8']], '<h1>Error</h1>', 'Internal Server Error'));
        $http->send(new Request('GET', 'https://down.example/?token=abc'), new \RuntimeException('Could not resolve host: down.example for https://down.example/?token=abc'));
        $http->send(new Request('DELETE', 'https://down.example/old'), null);
    }

    // The application reads its answers after the events, as each application does.
    private static function stream(Factory $http): void
    {
        $streamed = new Stream('data: one, data: two', true);
        $normal = new Stream('0123456789');
        $normal->seek(4);

        $http->send(new Request('GET', 'https://ai.example/chat'), new Response(200, ['Content-Type' => ['text/event-stream']], $streamed, 'OK'));
        $http->send(new Request('GET', 'https://ai.example/rest'), new Response(200, ['Content-Type' => ['text/plain']], $normal, 'OK'));

        $GLOBALS['bodies'] = [$streamed->getContents(), $normal->tell(), $normal->getContents()];
    }

    private static function parallel(Factory $http): void
    {
        $first = $http->start(new Request('GET', 'https://slow.example/1'), new Response(200));
        usleep(2000);
        $second = $http->start(new Request('GET', 'https://slow.example/2'), new Response(201));
        usleep(2000);

        foreach ([$second, $first] as $finish) {
            $finish();
        }
    }

    private static function manyCalls(Factory $http): void
    {
        for ($number = 1; $number <= 212; ++$number) {
            $http->send(new Request('GET', "https://stock.example/items/{$number}"), new Response(200));
        }
    }

    // The second call gets no end event, as too many redirects in Laravel. The third call uses the
    // same client.
    private static function redirects(Factory $http): void
    {
        $client = $http->client();
        $order = new Request('POST', 'https://api.example/orders', [], '{"id":7}');

        $client->send([$order, new Request('GET', 'https://api.example/login?token=abc')], new Response(200, [], 'Log in', 'OK'));
        $client->send([new Request('GET', 'https://api.example/loop'), new Request('GET', 'https://api.example/loop/1')], false, new Response(302));
        $client->send([new Request('GET', 'https://api.example/items')], new Response(200));
    }

    // Laravel throws an exception with the answer and sends no end event, for example with http_errors.
    // The first three calls use the same client, and the third stops before its answer. The last call
    // breaks off in its answer.
    private static function thrown(Factory $http): void
    {
        $client = $http->client();
        $request = static fn (): Request => new Request('GET', 'https://api.example/items/9');

        $client->send([$request()], false, new Response(503, [], 'Busy', 'Service Unavailable'));
        $client->send([$request()], false, new Response(404, [], 'Gone', 'Not Found'));
        $client->send([$request()], false);
        $http->client()->send([new Request('GET', 'https://api.example/export')], false, new Response(200, [], 'half'), 18);
    }

    // Each call has a client of its own, as Http::get() makes it.
    private static function manyThrown(Factory $http): void
    {
        for ($number = 1; $number <= 15; ++$number) {
            $http->client()->send([new Request('GET', "https://api.example/items/{$number}")], false, new Response(404));
        }

        $http->client()->send([new Request('GET', 'https://api.example/items/16')], new Response(200));
    }

    // A callback of the site signs each request.
    private static function changed(Factory $http): void
    {
        $sign = static fn (Request $request): Request => new Request($request->getMethod(), $request->getUri(), ['X-Date' => ['today']]);

        $http->client($sign)->send([new Request('GET', 'https://signed.example/items')], new Response(200));
        $http->client($sign)->send([new Request('GET', 'https://signed.example/down')], new \RuntimeException('The time is up.'));
    }

    // The handler of Laravel does this when a page that already sent output fails.
    private static function brokenEnd(Factory $http): void
    {
        register_shutdown_function(static fn () => throw new \RuntimeException('Headers already sent.'));

        $http->send(new Request('GET', 'https://api.example/items'), new Response(200));
    }

    private static function stopped(Factory $http): void
    {
        $http->start(new Request('GET', 'https://slow.example/export'), new Response(200));

        exit;
    }
}
