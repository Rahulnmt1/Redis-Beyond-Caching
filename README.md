<p align="center">
  <img src="assets/shri-radha.png" alt="श्री राधा" width="200">
</p>

# Redis Beyond Caching — Banking Showcase

Interactive Next.js showcase of Redis beyond caching for banking: a data-structures hub and module deep dives (Search, JSON, TimeSeries, Probabilistic, Vector Sets and more) running live against Redis Software 8.

## Contents

- [`backups/`](backups/)
- [`infra/`](infra/)
- [`public/`](public/)
- [`scripts/`](scripts/)
- [`src/`](src/)

## Run it locally

Needs Docker Desktop and Node.js. With the secrets linked (next section):

```bash
infra/up.sh      # Redis Software cluster and database, Redis Insight, Prometheus and Grafana, all in Docker
npm run dev      # the app, on http://localhost:3004
```

`infra/up.sh` is safe to re-run: it starts what is stopped and recreates what is missing, for example after a Docker Desktop reset. The app reseeds its demo data on first use. `infra/down.sh` stops everything and keeps the data; `infra/down.sh --teardown` removes it.

Every URL, login and endpoint is written to `ACCESS.md` in the project root by `infra/write-access.sh`, which the up and down scripts call. That file is private: mode 600 and gitignored.

## Configuration & secrets

Confidential files (`.env`, credentials, keys) are kept out of this repository in the owner's private vault. Link them into a fresh clone with:

```bash
export DEMO_SECRETS_DIR=~/Documents/RWork/secrets   # default location
./link-secrets.sh
```
