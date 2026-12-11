# 5. AI Use Log

**Tool:** Claude Code (Anthropic), Claude Opus 5.5 model, in VS Code,
2026-11-21 to 2026-12-10. The AI wrote and edited code and docs and ran tests.
The student made every commit.

| Section | What AI was used for (Didnt have prompts saved for the following sections in this table) | Files |
|---|---|---|
| Database setup | Wrote the script that loads or resets the database | `Init_DB.py` |
| Database schema | Added to the supplied schema: request keys, website views, cancelling by request, sign-in tables and functions | `sql/01_schema.sql` |
| Database security | Wrote the per-app database roles, the password setup and the first-start checks | `sql/00_check_env.sh`, `sql/04_roles.sql`, `sql/05_passwords.sh` |
| Database tests | Wrote the test script for the data rules | `sql/tests/verify.sql` |
| Website | Connected the existing pages to the database and the Redis queue | `src/includes/data.php`, `src/redis.php`, other `src/` pages |
| Sign-in | Wrote the sign-in and sign-out pages and the session handling | `src/login.php`, `src/logout.php`, `src/includes/bootstrap.php` |
| Processor | Wrote its Docker image; changed the supplied processor's cancel call and Redis login | `processor/` |
| Docker setup | Added the PHP Redis extension; added Redis users, database roles, `.env` passwords and a healthcheck to the supplied compose file | `Dockerfile`, `docker-compose.yml`, `.env.example`, `.gitignore` |
| Documentation | Updated Milestone docs 01–03 to match the code; wrote the README, the decision log and this log | `Milestone_1/`, `README.md` |
| Staying on track | Checked the work against all milestones and pointed out what was still missing or out of date, such as the database roles and Redis users the architecture called for, the test script the data model cited before it existed, and docs that no longer matched the code | — |
| General help | Gave the pip command to install psycopg; explained why Arch Linux blocks `pip install` into the system Python, and how to use a project virtual environment (the `.venv` folder) instead and select it in VS Code so the import warnings go away; explained how to update the folder with `git pull` | — |
