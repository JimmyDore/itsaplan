# itsaplan

Self-hosted [It's a Plan](https://github.com/croffasia/itsaplan) at https://linear.jimmydore.fr.

This repo holds only the deployment: `docker-compose.yml` runs upstream's published images on the
Hetzner box, and `.github/workflows/deploy.yml` deploys on every push to `main`. See
[deploy/README.md](deploy/README.md).
