# Website screenshots

Screenshots of the running website at http://localhost:8888, taken while
signed out. The image files are in [screenshots/](screenshots/). They are
evidence for the "Web and mobile client access" row in
[02_syllabus_coverage.md](02_syllabus_coverage.md).

## 1. Events page (signed out)

![Events page, signed out](screenshots/01_events_signed_out.png)

File: [screenshots/01_events_signed_out.png](screenshots/01_events_signed_out.png)

The home page ([src/index.php](../src/index.php)) shows each event as a ticket.
Each row of squares stands for the event's seats: dark squares are confirmed
seats and light squares are free. The number on the right is the seats left
(capacity minus confirmed), read from the `v_event_availability` view.

| Event | Code | Campus | Seats left | Confirmed | Status in the database |
|---|---|---|---|---|---|
| San Francisco 49ers Fan Watch Party | `FF-49ERS-WP` | North | 27 of 49 | 22 | `OPEN` |
| Miami Heat Fan Watch Party | `FF-HEAT-WP` | South | 15 of 30 | 15 | `OPEN` |
| WWE History Night: Ric Flair Career Discussion | `FF-WWE-HIST` | North | 0 of 16 | 16 | `FULL` |
| Fan Fest Sports Trivia Night | `FF-TRIVIA` | South | 25 of 25 | 0 | `CLOSED` |

- **49ers and WWE** match the seed data in
  [sql/03_seed_reservation_requests.sql](../sql/03_seed_reservation_requests.sql)
  (FAN-0001 to FAN-0022, and FAN-0001 to FAN-0016).
- **Heat** shows 15 confirmed. The seed data confirms 14 (FAN-0010 to
  FAN-0023), so one more Heat request was confirmed after the demo data was
  loaded.
- **WWE** is full, so the page disables its button and shows **Sold out**.
- **Trivia** was seeded with registration closed (`CLOSED`), but the page
  still shows **Request seat**. [src/index.php](../src/index.php) disables the
  button only when an event is full. It doesn't check whether registration is
  open. A request for Trivia is still rejected by `request_reservation()` with
  `REJECTED_REGISTRATION_CLOSED`, so no seat can be booked.
- No one is signed in, so the side panel asks the visitor to sign in before
  they can request a seat or see their ticket wallet.

## 2. Sign-in page

![Sign-in page](screenshots/02_sign_in.png)

File: [screenshots/02_sign_in.png](screenshots/02_sign_in.png)

The sign-in page ([src/login.php](../src/login.php)) takes an email address or
an attendee ID (for example `FAN-0001`) and a password. The note under the
button gives the lockout rule: after 5 wrong passwords in a row, the account is
locked for 15 minutes.
