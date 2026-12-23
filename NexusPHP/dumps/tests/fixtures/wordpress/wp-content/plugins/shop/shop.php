<?php

declare(strict_types=1);

// A plugin of the site. Its code is outside wp-includes/ and wp-admin/.

function shop_page(string $action): void
{
    global $wpdb;

    if ($action === 'queries') {
        $wpdb->get_results("SELECT * FROM wp_posts WHERE post_status = 'publish'");
        $wpdb->get_results('SELECT * FROM wp_users');
    }

    if ($action === 'schedule') {
        wp_schedule_event(1700000000, 'hourly', 'shop_cleanup');
        as_enqueue_async_action('shop_send_mail', [], 'shop');
    }

    if ($action === 'wrong') {
        _doing_it_wrong('shop_page', 'Use shop_render instead.');
        @trigger_error('A silenced warning.', E_USER_WARNING);
    }

    if ($action === 'export') {
        require ABSPATH.'wp-shop-export.php';
    }

    if ($action === 'calls') {
        shop_calls();
    }

    if ($action === 'morecalls') {
        shop_more_calls();
    }

    if ($action === 'monitor') {
        require WP_CONTENT_DIR.'/plugins/query-monitor/db.php';
        $monitored = new QM_DB();
        $monitored->get_results('SELECT * FROM wp_options');
    }
}

// The answers go to the test. So the test sees that the plugin gets each answer unchanged.
function shop_calls(): void
{
    $json = ['headers' => ['Content-Type' => 'application/json', 'X-Api-Key' => 'abc'], 'body' => '{"password":"abc","page":2}'];
    $file = tempnam(sys_get_temp_dir(), 'nexus');

    add_filter('pre_http_request', static fn (mixed $pre, array $args, string $url): mixed => str_contains($url, 'cache.example') ? ['body' => 'cached'] : $pre, 10, 3);

    $GLOBALS['answers'] = [
        wp_remote_request('https://payments.example/v2/payments?page=2', ['method' => 'POST'] + $json)['body'],
        wp_remote_request('https://cache.example/items')['body'],
        wp_remote_request('https://payments.example/login', ['method' => 'POST', 'body' => ['user' => 'tim', 'login' => ['pass' => 'abc']], 'cookies' => ['a' => 'b']])['body'],
        wp_remote_request('https://down.example/')->get_error_message(),
        wp_remote_request('https://log.example/', ['method' => 'POST', 'blocking' => false, 'body' => 'event=1'])['body'],
        wp_remote_request('https://127.0.0.1/wp-cron.php?doing_wp_cron=1700000000.1', ['method' => 'POST', 'blocking' => false])['body'],
        wp_remote_request('https://files.example/export', ['stream' => true, 'filename' => $file])['body'],
    ];

    unlink($file);
}

// The last call never ends, because PHP stops during the call. The cache answers the call before it.
function shop_more_calls(): void
{
    add_filter('pre_http_request', static fn (mixed $pre, array $args, string $url): mixed => match (true) {
        str_contains($url, 'cache.example') => ['body' => 'cached'],
        str_contains($url, 'slow.example') => exit,
        default => $pre,
    }, PHP_INT_MAX, 3);

    wp_remote_request('https://items.example/list?sort=name#top', ['body' => ['page' => 2, 'api_key' => 'abc']]);
    wp_remote_request('https://moved.example/');
    wp_remote_request('https://cache.example/items');
    wp_remote_request('https://slow.example/export');
}

add_action('shop_cleanup', static function (): void {
    $GLOBALS['wpdb']->query('DELETE FROM wp_shop_carts WHERE expired = 1');
});

add_action('shop_send_mail', static function (): void {
    $GLOBALS['wpdb']->query('SELECT * FROM wp_shop_mail');
});

add_action('shop_fail', static function (): void {
    throw new RuntimeException('The mail server is down.');
});
