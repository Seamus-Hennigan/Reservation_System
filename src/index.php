<?php
declare(strict_types=1);
require __DIR__ . '/includes/bootstrap.php';

// Events are public; requesting a seat and the ticket wallet need a signed-in attendee.
$me       = current_attendee();
$events   = get_events();
$requests = $me ? get_requests_for($me['code']) : [];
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
          <?php $here = '/?event=' . $ev['id'] . '#request'; ?>
          <a class="btn" href="<?= e($me ? $here : sign_in_url($here)) ?>">Request seat</a>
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

      <?php if (!$me): ?>
        <p class="muted">Sign in to request a seat.</p>
        <a class="btn btn--lg" href="<?= e(sign_in_url('/#request')) ?>">Sign in</a>
      <?php else: ?>
      <form method="post" action="/submit.php" class="form">
        <?= csrf_field() ?>
        <input type="hidden" name="request_key" value="<?= e($old['request_key'] ?? new_request_key()) ?>">
        <p class="small requester">Requesting as <strong><?= e($me['first_name'] . ' ' . $me['last_name']) ?></strong>
          <span class="mono"><?= e($me['code']) ?></span></p>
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
      <?php endif; ?>
    </section>

    <section id="wallet" aria-labelledby="wallet-h" class="wallet">
      <h2 id="wallet-h" class="h2">Ticket wallet</h2>

      <?php if (!$me): ?>
        <p class="muted small"><a href="<?= e(sign_in_url('/#wallet')) ?>">Sign in</a> to see your tickets.</p>
      <?php elseif (!$requests): ?>
        <p class="muted small">You have no requests yet.</p>
      <?php endif; ?>

      <?php foreach ($requests as $r): [, , $meaning] = status_info($r['status']); ?>
        <a class="stub" href="<?= e(status_url($r)) ?>">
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
