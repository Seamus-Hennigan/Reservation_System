<?php
// Shared Redis connection (phpredis). Settings come from docker-compose.yml (web.environment).
// Redis holds the request queue and "pending" status only; it never decides a reservation.
function redis_conn(): Redis
{
    static $redis = null;
    if ($redis === null) {
        $r = new Redis();
        $r->connect(getenv('REDIS_HOST') ?: 'redis', (int) (getenv('REDIS_PORT') ?: 6379), 2.0);
        $r->setOption(Redis::OPT_READ_TIMEOUT, 2.0);
        // ACL user 'web' (docker-compose.yml): may only XADD to the request
        // stream and use the pending/attendee keys.
        if (getenv('REDIS_USER')) {
            $r->auth([getenv('REDIS_USER'), (string) getenv('REDIS_PASSWORD')]);
        }
        $redis = $r;
    }
    return $redis;
}
