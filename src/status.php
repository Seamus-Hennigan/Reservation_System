<?php
declare(strict_types=1);
require __DIR__ . '/includes/bootstrap.php';

$me = require_attendee();

// ?key=<request_key> works from the moment a request is queued; ?id=REQ-<n> for
// older rows that have no key (e.g. the seed data).
$key     = is_string($_GET['key'] ?? null) ? $_GET['key'] : '';
$id      = is_string($_GET['id'] ?? null) ? $_GET['id'] : '';
$request = $key !== '' ? get_request_by_key($key) : ($id !== '' ? get_request($id) : null);
$flash   = take_flash();

// Another attendee's request looks exactly like one that doesn't exist.
if ($request !== null && $request['attendee_id'] !== $me['code']) {
    $request = null;
}

if (!$request) {
    http_response_code(404);
}

render_header($request ? $request['id'] : 'Request not found', 'wallet');
?>
<div class="narrow">
  <a class="back" href="/#wallet">← Ticket wallet</a>

  <?php if (!$request): ?>
    <h1 class="h1">Request not found</h1>
    <p>We couldn't find a request with ID <span class="mono"><?= e($key !== '' ? $key : $id) ?></span>. Check the ID on your ticket.</p>
  <?php else:
      [$label, , $meaning] = status_info($request['status']);
  ?>
    <h1 class="h1">Your request</h1>

    <?php if ($flash): ?>
      <p class="notice notice--<?= e($flash['type']) ?>" role="<?= $flash['type'] === 'error' ? 'alert' : 'status' ?>"><?= e($flash['message']) ?></p>
    <?php endif; ?>

    <article class="ticket ticket--vertical">
      <div class="ticket__body">
        <span class="mono-label"><?= e($request['id']) ?> · <?= e($request['campus']) ?></span>
        <h2 class="ticket__title"><?= e($request['event_name']) ?></h2>
        <span class="muted">Attendee <?= e($request['attendee_id']) ?> · 1 seat · requested <?= e($request['created_at']) ?></span>
      </div>
      <div class="ticket__stub">
        <?= stamp($request['status'], 'stamp--lg') ?>
        <p class="status-text">
          <?= e($meaning) ?>
          <?php if ($request['reason']): ?><br>Reason: <?= e($request['reason']) ?><?php endif; ?>
          <?php if ($request['status'] === 'pending'): ?><br>This page updates when it's Confirmed or Rejected.<?php endif; ?>
        </p>

        <?php if ($request['status'] === 'confirmed'): ?>
          <form method="post" action="/cancel.php" class="form">
            <?= csrf_field() ?>
            <input type="hidden" name="request_id" value="<?= e($request['id']) ?>">
            <input type="hidden" name="request_key" value="<?= e(new_request_key()) ?>">
            <button type="submit" class="btn btn--danger">Cancel reservation</button>
          </form>
        <?php endif; ?>
      </div>
    </article>

    <?php if (in_array($request['status'], ['pending', 'cancellation_requested'], true)): ?>
      <noscript><p class="muted small">Refresh this page to check for updates.</p></noscript>
      <script>setTimeout(() => location.reload(), 5000);</script>
    <?php endif; ?>
  <?php endif; ?>
</div>
<?php render_footer();
