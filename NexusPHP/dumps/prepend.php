<?php

declare(strict_types=1);

/*
 * Nexus runs this file before each PHP script through the stub of the PHP version (see "Stub
 * contract" in docs/dump-viewer-build.md). PHP runs it for every request of every site. So it only
 * defines dump() and dd(). It loads hooks.php only when a switch for queries, log lines, jobs or
 * HTTP calls is on. The library loads at the first event. A request of a public link also gets the
 * filters of WooCommerce (group 4, 4c).
 */

namespace Nexus\Dumps {
    // The one check of the library for a command. The embed SAPI counts as a command, as in
    // VarDumper of Symfony.
    function isCli(): bool
    {
        return \in_array(\PHP_SAPI, ['cli', 'phpdbg', 'embed'], true);
    }

    // The one check of the library for a test run, which sends nothing. PHP builds $_SERVER for
    // each request that loads a file that names it. So the caller gives it.
    function isTestRun(array $server): bool
    {
        if (\class_exists('PHPUnit\Framework\TestCase', false)) {
            return true;
        }

        if (($server['APP_ENV'] ?? \getenv('APP_ENV')) === 'testing') {
            return true;
        }

        if (!isCli()) {
            return false;
        }

        $script = \basename((string) ($server['SCRIPT_FILENAME'] ?? ''));

        if (\in_array($script, ['phpunit', 'pest', 'paratest'], true)) {
            return true;
        }

        return $script === 'artisan' && ($server['argv'][1] ?? null) === 'test';
    }

    // PHP finds a relative prepend file through include_path, as without Nexus. An absolute path
    // stays as it is.
    function userPrepend(): ?string
    {
        $file = SETTINGS['userPrepend'] ?? null;

        if (!\is_string($file)) {
            return null;
        }

        if ($file === '') {
            return null;
        }

        if (!\str_starts_with($file, '/')) {
            $file = \stream_resolve_include_path($file);
        }

        if ($file === false) {
            return null;
        }

        return \is_file($file) ? $file : null;
    }

    // A class name of this namespace that does not exist must not stop the script with an error.
    function library(): void
    {
        static $registered = false;

        if ($registered) {
            return;
        }

        $registered = true;

        \spl_autoload_register(static function (string $class): void {
            if (!\str_starts_with($class, 'Nexus\\Dumps\\')) {
                return;
            }

            $name = \str_replace('\\', '/', \substr($class, 12));
            $file = \str_starts_with($name, 'VarDumper/')
                ? __DIR__.'/vendor/var-dumper/'.\substr($name, 10).'.php'
                : __DIR__."/src/{$name}.php";

            if (\is_file($file)) {
                require $file;
            }
        });
    }

    // The folder of the script of a command as an absolute path without "." and "..". It keeps a
    // symbolic link as written. A crontab starts a script of a site from another folder.
    function scriptFolder(array $server): ?string
    {
        $script = (string) ($server['SCRIPT_FILENAME'] ?? '');

        if ($script === '') {
            return null;
        }

        if (!\str_starts_with($script, '/')) {
            $workingFolder = \getcwd();

            if ($workingFolder === false) {
                return null;
            }

            $script = "{$workingFolder}/{$script}";
        }

        $parts = [];

        foreach (\explode('/', \dirname($script)) as $part) {
            if (\in_array($part, ['', '.'], true)) {
                continue;
            }

            if ($part === '..') {
                \array_pop($parts);

                continue;
            }

            $parts[] = $part;
        }

        return '/'.\implode('/', $parts);
    }

    // A switch of the stub. Without a key only dumps are on. So an old stub keeps working.
    function catches(string $switch): bool
    {
        return (SETTINGS[$switch] ?? $switch === 'dumps') === true;
    }

    // WordPress finds wp-config.php in its own folder or in the folder above it.
    function wordPressConfig(string $folder): ?string
    {
        $folder = \rtrim($folder, '/');

        if ($folder === '') {
            return null;
        }

        foreach ([$folder, \dirname($folder)] as $candidate) {
            if (\is_file("{$candidate}/wp-config.php")) {
                return "{$candidate}/wp-config.php";
            }
        }

        return null;
    }

    // A request of a public link gets the filters of WooCommerce (group 4, 4c). getenv() reads the
    // value of this request. So PHP does not build $_SERVER for each request.
    function publicLink(): void
    {
        $host = \getenv('NEXUS_SHARE_HOST');

        if (!\is_string($host) || $host === '') {
            return;
        }

        library();
        PublicLink::add($host);
    }
}

namespace {
    if (!\defined('Nexus\Dumps\SETTINGS')) {
        return;
    }

    // The prepend file of the user runs first and in the global scope, as PHP runs it without Nexus.
    // A variable here would be a global variable of the site. So the path is found two times.
    if (\Nexus\Dumps\userPrepend() !== null) {
        include_once \Nexus\Dumps\userPrepend();
    }

    // The filters of a link need no switch of the dump viewer. So a stub of another version keeps
    // them.
    \Nexus\Dumps\publicLink();

    if ((\Nexus\Dumps\SETTINGS['version'] ?? null) !== 1) {
        return;
    }

    // The site loads its own dump() later. Each such file of a package checks function_exists()
    // first, as the dump.php file of Symfony does. So dump() of Nexus must exist before hooks.php
    // loads Composer of a Laravel site. PHP runs this for each request. So the switches are read
    // here without a call of catches().
    if ((\Nexus\Dumps\SETTINGS['dumps'] ?? true) === true) {
        if (!\function_exists('dump')) {
            function dump(mixed ...$vars): mixed
            {
                \Nexus\Dumps\library();

                return \Nexus\Dumps\Catcher::instance()->dumpValues($vars);
            }
        }

        if (!\function_exists('dd')) {
            function dd(mixed ...$vars): never
            {
                \Nexus\Dumps\library();
                \Nexus\Dumps\Catcher::instance()->dumpAndExit($vars);
            }
        }
    }

    if (
        (\Nexus\Dumps\SETTINGS['queries'] ?? false) === true
        || (\Nexus\Dumps\SETTINGS['logs'] ?? false) === true
        || (\Nexus\Dumps\SETTINGS['jobs'] ?? false) === true
        || (\Nexus\Dumps\SETTINGS['http'] ?? false) === true
    ) {
        require __DIR__.'/hooks.php';
        \Nexus\Dumps\hook();
    }
}
