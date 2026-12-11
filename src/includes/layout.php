<?php
// Shared page chrome: header, system-status banner, footer.
declare(strict_types=1);

function render_header(string $title, string $active = 'events'): void
{
    $down = array_keys(array_filter(get_system_status(), fn ($up) => !$up));
    $me   = current_attendee();
    ?>
<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title><?= e($title) ?> · Campus Fan Fest</title>
<link rel="preconnect" href="https://fonts.googleapis.com">
<link rel="preconnect" href="https://fonts.gstatic.com" crossorigin>
<link rel="stylesheet" href="https://fonts.googleapis.com/css2?family=Space+Grotesk:wght@500;600;700&amp;family=IBM+Plex+Mono:wght@400;600&amp;family=Inter:wght@400;500;600;700&amp;display=swap">
<link rel="stylesheet" href="/assets/css/style.css">
</head>
<body>
<a class="skip" href="#main">Skip to content</a>
<header class="topbar">
  <div class="wrap topbar__inner">
    <a class="brand" href="/">
      <span class="brand__name">Campus Fan Fest</span>
      <span class="brand__tag">BOX OFFICE</span>
    </a>
    <nav class="nav" aria-label="Main">
      <a href="/#events"<?= $active === 'events' ? ' aria-current="page"' : '' ?>>Events</a>
      <a href="/#wallet"<?= $active === 'wallet' ? ' aria-current="page"' : '' ?>>
        <svg width="18" height="18" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" aria-hidden="true"><path d="M3 8a2 2 0 0 1 2-2h14a2 2 0 0 1 2 2v2a2 2 0 0 0 0 4v2a2 2 0 0 1-2 2H5a2 2 0 0 1-2-2v-2a2 2 0 0 0 0-4z"/></svg>
        Ticket wallet
      </a>
      <?php if ($me): ?>
        <span class="nav__user"><?= e($me['first_name'] . ' ' . $me['last_name']) ?><span class="nav__code"><?= e($me['code']) ?></span></span>
        <form method="post" action="/logout.php" class="nav__form">
          <?= csrf_field() ?>
          <button type="submit" class="nav__btn">Sign out</button>
        </form>
      <?php else: ?>
        <a href="/login.php"<?= $active === 'signin' ? ' aria-current="page"' : '' ?>>Sign in</a>
      <?php endif; ?>
    </nav>
  </div>
</header>
<?php if ($down): ?>
<div class="banner" role="status">
  <div class="wrap banner__inner">
    <svg width="20" height="20" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" aria-hidden="true"><path d="M12 9v4M12 17h.01"/><path d="M10.3 3.9 2.4 18a2 2 0 0 0 1.7 3h15.8a2 2 0 0 0 1.7-3L13.7 3.9a2 2 0 0 0-3.4 0z"/></svg>
    <strong><?= e(implode(', ', $down)) ?> offline.</strong>
    <span>New requests stay Pending. Nothing is confirmed until it's back.</span>
  </div>
</div>
<?php endif; ?>
<main id="main" class="wrap">
<?php
}

function render_footer(): void
{
    ?>
</main>
<footer class="footer wrap">Campus Fan Fest is a fictional event. Seats are reserved only when a ticket shows Confirmed.</footer>
</body>
</html>
<?php
}

/** A status stamp: <span class="stamp stamp--confirmed">CONFIRMED</span> */
function stamp(string $status, string $extraClass = ''): string
{
    [$label, $mod] = status_info($status);
    return '<span class="stamp stamp--' . e($mod) . ($extraClass ? ' ' . e($extraClass) : '') . '">' . e($label) . '</span>';
}
