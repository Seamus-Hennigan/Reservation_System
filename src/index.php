<?php
declare(strict_types=1);
require __DIR__ . '/includes/bootstrap.php';

// The attendee whose wallet is shown: ?attendee=... sets it for the session.
if (isset($_GET['attendee']) && is_string($_GET['attendee'])) {
    $_SESSION['attendee'] = trim($_GET['attendee']);
}
$attendee = $_SESSION['attendee'] ?? '';

$events   = get_events();
$requests = $attendee !== '' ? get_requests_for($attendee) : [];
$flash    = take_flash();
$old      = $flash['old'] ?? [];

$selectedEvent = (int) ($old['event_id'] ?? ($_GET['event'] ?? 0));

render_header('Events', 'events');
?>
<div class="layout">
  <section id="events" class="layout__main" aria-labelledby="events-h">
    <h1 id="events-h" class="h1">Pick your watch party</h1>

    <?php foreach ($events as $ev):
        $left = max(0, $ev['capacity'] - $ev['confirmed']);
        $full = $left === 0;
    ?>
    <article class="ticket<?= $full ? ' ticket--full' : '' ?>">
      <div class="ticket__body">
        <span class="mono-label"><?= e($ev['code']) ?> · <?= e($ev['campus']) ?></span>
        <h2 class="ticket__title"><?= e($ev['name']) ?></h2>
        <div class="seats" role="img" aria-label="<?= e("{$ev['confirmed']} of {$ev['capacity']} seats confirmed") ?>">
          <?php for ($i = 0; $i < $ev['capacity']; $i++): ?><span class="seat<?= $i < $ev['confirmed'] ? ' seat--taken' : '' ?>"></span><?php endfor; ?>
        </div>
        <span class="muted small">
          <?php if ($full): ?>Sold out · <?= e($ev['confirmed']) ?> confirmed
          <?php elseif ($left === 1): ?>Last seat · <?= e($ev['confirmed']) ?> confirmed
          <?php else: ?>Each square is a seat · <?= e($ev['confirmed']) ?> confirmed<?php endif; ?>
        </span>
      </div>
      <div class="ticket__stub">
        <div class="ticket__count">
          <span class="ticket__num<?= $left === 1 ? ' is-hot' : '' ?>"><?= e($left) ?></span>
          <span class="muted small">seats left of <?= e($ev['capacity']) ?></span>
        </div>
        <?php if ($full): ?>
          <span class="btn btn--off" aria-disabled="true">Sold out</span>
        <?php else: ?>
          <a class="btn" href="/?event=<?= e($ev['id']) ?>#request">Request seat</a>
        <?php endif; ?>
      </div>
    </article>
    <?php endforeach; ?>
  </section>

  <aside class="layout__side">
    <section id="request" class="card" aria-labelledby="request-h">
      <h2 id="request-h" class="h2">Request a seat</h2>

      <?php if ($flash): ?>
        <p class="notice notice--<?= e($flash['type']) ?>" role="<?= $flash['type'] === 'error' ? 'alert' : 'status' ?>"><?= e($flash['message']) ?></p>
      <?php endif; ?>

      <form method="post" action="/submit.php" class="form">
        <?= csrf_field() ?>
        <input type="hidden" name="request_key" value="<?= e($old['request_key'] ?? new_request_key()) ?>">
        <label class="field">Attendee ID
          <input name="attendee_id" class="mono" required maxlength="32" autocomplete="off"
                 value="<?= e($old['attendee_id'] ?? $attendee) ?>">
        </label>
        <label class="field">Event
          <select name="event_id" required>
            <option value="">Choose an event</option>
            <?php foreach ($events as $ev): $full = $ev['confirmed'] >= $ev['capacity']; ?>
              <option value="<?= e($ev['id']) ?>"<?= $selectedEvent === $ev['id'] ? ' selected' : '' ?>>
                <?= e($ev['name']) ?><?= $full ? ' (sold out)' : '' ?>
              </option>
            <?php endforeach; ?>
          </select>
        </label>
        <button type="submit" class="btn btn--lg">Send request</button>
        <p class="muted small">Your ticket shows Pending until it's processed. Sending the same request twice won't book two seats.</p>
      </form>
    </section>

    <section id="wallet" aria-labelledby="wallet-h" class="wallet">
      <h2 id="wallet-h" class="h2">Ticket wallet</h2>

      <form method="get" action="/#wallet" class="lookup">
        <label class="sr-only" for="lookup-id">Attendee ID</label>
        <input id="lookup-id" name="attendee" class="mono" placeholder="Attendee ID" maxlength="32" value="<?= e($attendee) ?>">
        <button type="submit" class="btn btn--ghost">Show</button>
      </form>

      <?php if ($attendee === ''): ?>
        <p class="muted small">Enter your attendee ID to see your tickets.</p>
      <?php elseif (!$requests): ?>
        <p class="muted small">No requests for <?= e($attendee) ?> yet.</p>
      <?php endif; ?>

      <?php foreach ($requests as $r): [, , $meaning] = status_info($r['status']); ?>
        <a class="stub" href="/status.php?id=<?= urlencode($r['id']) ?>">
          <span class="stub__text">
            <span class="mono-label"><?= e($r['id']) ?></span>
            <span class="stub__event"><?= e($r['event_name']) ?></span>
            <span class="muted small"><?= e($r['reason'] ?? $meaning) ?></span>
          </span>
          <?= stamp($r['status']) ?>
        </a>
      <?php endforeach; ?>
    </section>
  </aside>
</div>
<?php render_footer();
