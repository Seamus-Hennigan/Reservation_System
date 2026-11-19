<?php
require __DIR__ . '/db.php';

try {
    $version = db()->query('SELECT version()')->fetchColumn();
    echo 'Connected to: ' . htmlspecialchars($version);
} catch (PDOException $e) {
    http_response_code(500);
    echo 'Database connection failed.';
    error_log($e->getMessage());
}
