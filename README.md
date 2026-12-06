# Taiga Docker — security-hardened fork

This is [marshalleq](https://github.com/marshalleq)'s fork of Taiga's official Docker deployment. **Clone this repo to install Taiga** — it's the one place that has the `docker-compose.yml`, `.env` and launch scripts, pulling pre-built, vulnerability-scanned images instead of building from source.

### Why this fork exists

Upstream `taiga-docker` pulls `taigaio/*:latest` images and infrastructure images (Postgres, RabbitMQ, nginx) that go years without a refresh. A scan of what was actually running turned up thousands of known CVEs sitting in production, a handful of real application-level bugs, and one outright authentication bypass. This fork exists to keep that number near zero on an ongoing basis, not just fix it once.

### What's been done so far (as of 2026-12-05)

**Image vulnerabilities (Trivy, all severities, full image scan):**

| | Before | After |
|---|---:|---:|
| Total | 2,217 | 577 |
| Critical | 69 | 0 |
| High | 806 | 153 |

**1,640 vulnerabilities eliminated.** `taiga-front` and `taiga-events` now scan at **zero** detected vulnerabilities, and nothing in the stack has an open critical.

How it got there:
- **Own images, built and scanned on every change**: `docker-compose.yml` now pulls `taiga-back`, `taiga-front`, `taiga-events` and `taiga-protected` from `ghcr.io/marshalleq/*` — each one built from source and vulnerability-scanned by its own repo's GitHub Actions on every push to `main`, instead of trusting upstream's stale pre-built images. Run `docker compose pull` any time to get the latest scanned build.
- **Infrastructure images brought current**: Postgres 12.3 → 17, RabbitMQ 3.8 → 4, nginx 1.19-alpine → stable-alpine.
- **Closed an actual authentication bypass**: `taiga-events` was letting a client subscribe to project events without checking project membership or token validity first — fixed.
- **Framework and dependency upgrades**: Django 3.2 → 5.2 LTS, AngularJS 1.5.10 → 1.8.3, jQuery → 3.8.0, bleach (fixed 2 CVEs), removed `python-jose` entirely (fixed 11 CVEs in its dependency chain).
- **Stopped leaking secrets**: OAuth tokens were being printed to stdout by the Jira/Trello importers — fixed; CI workflow permissions locked down to least-privilege.
- **Real bugs fixed along the way**: an AngularJS binding-timing bug that broke the profile page, Timeline tab, and several project-creation forms across 9 controllers; a lightbox that showed raw template text instead of rendering; kanban card titles that didn't navigate.
- **A `TAIGA_SCHEME=http` misconfiguration behind a reverse-TLS-terminating proxy** (a common deployment pattern) was causing mixed-content warnings on media URLs — now documented to use `https` whenever TLS is terminated upstream.

### What's left open

- `taiga-back`: 4 CodeQL alerts for clear-text logging of sensitive data in the Jira/Trello importers (beyond the stdout fix above).
- `taiga-front`: 11 Dependabot alerts, all in build-time-only dev dependencies (`tar`, `cross-spawn`, `fast-xml-parser`, `decode-uri-component`) pulled in by its old gulp/karma toolchain — not present in the shipped image, but still open.
- `taiga-front-next`: Dependabot alerts aren't enabled on it yet.
- The remaining 577 image vulnerabilities split into two different waits, not action items:
  - `postgres:17-alpine`, `rabbitmq:4-management-alpine`, `nginx:stable-alpine` (162 total) are pure vendor images with no Dockerfile of ours — every one of them already has a published fix, just waiting on the upstream image maintainers' next rebuild. Managed through Arcane rather than a script here.
  - `taiga-back` (222) and `taiga-protected` (193) are our own builds, already rebuilt as of 2026-12-05 to pick up everything fixable today — what's left there has no vendor fix published yet (mostly Debian base-OS packages). Their weekly CI rebuild (Sundays) picks up new fixes automatically; `taiga-protected`'s last rebuild took it from 232 to 193 with 0 criticals.
- `taiga-front` carries 16 pre-existing failing unit tests, unrelated to security, inherited from upstream.

*(This section is kept current by hand as fixes land — if it looks stale, assume it is and ask.)*

### Getting it

```sh
git clone https://github.com/marshalleq/taiga-docker.git
cd taiga-docker
```

Edit `.env` (see **Configuration** below — at minimum set `SECRET_KEY`, `POSTGRES_PASSWORD`, `TAIGA_DOMAIN` and `TAIGA_SCHEME`), then:

```sh
docker compose pull   # get the latest scanned images
./launch-taiga.sh     # or: docker compose up -d
```

> **Note:**
> You can access the [older docker installation guide](https://docs.taiga.io/setup-production.old.html#setup-prod-with-docker-old) for documentation purposes, intended just for earlier versions of Taiga (prior to ver. 6.6.0)

### Customizing your deployment (different port, bind-mounted volumes, etc.)

Don't edit `docker-compose.yml` directly for a real site - that turns your clone into a one-off that `git pull` can't cleanly update any more, and nobody else (including future you) can tell what you changed or why.

Instead, add a `docker-compose.override.yml` next to it. Compose loads and merges it automatically - no flags, no change to any command in this README. For example, to serve on port `9001` instead of the default `9000`, and keep your volumes as plain host directories instead of Docker-managed volumes:

```yaml
services:
  taiga-gateway:
    ports: !override
      - "9001:80"

volumes:
  taiga-static-data:
    driver: local
    driver_opts: { type: none, o: bind, device: /srv/taiga/static }
  taiga-media-data:
    driver: local
    driver_opts: { type: none, o: bind, device: /srv/taiga/media }
  taiga-db-data:
    driver: local
    driver_opts: { type: none, o: bind, device: /srv/taiga/db }
  taiga-async-rabbitmq-data:
    driver: local
    driver_opts: { type: none, o: bind, device: /srv/taiga/async-rabbitmq }
  taiga-events-rabbitmq-data:
    driver: local
    driver_opts: { type: none, o: bind, device: /srv/taiga/events-rabbitmq }
```

The `!override` tag on `ports` matters - without it, Compose appends to the list instead of replacing it, and you'd end up publishing *both* ports. Mapping-valued overrides like `driver_opts` don't need it; they merge in cleanly on their own.

Keep `docker-compose.yml` itself identical to this repo's and your overrides in `docker-compose.override.yml`, and `git pull` + `./upgrade-taiga.sh` keep working exactly as documented below, indefinitely - your customization travels with you across every future update instead of silently diverging from it.

### Migrating from the original taiga-docker

This is for an existing site running `taigaio/taiga-docker` (or any clone of it that isn't already tracking this fork) that you want to move onto the hardened images without losing data. If you're already on this fork, skip to **Upgrading an existing install** below.

**Do this in place, in the directory you already have running.** Compose names your database and media volumes after your directory's name by default. Starting from a fresh clone in a different directory creates new, empty volumes with different names - your real data isn't lost, it's just sitting unattached under the old directory, and Taiga starts with nothing. Staying in place is also what keeps your `.env` - the file with your actual secrets - completely untouched throughout.

1. **Note what you've customized.** Open your current `docker-compose.yml` and check two things: the `taiga-gateway` service's `ports:` line (what host port are you actually serving on?), and the top-level `volumes:` section (does any volume have a `driver_opts:` block, meaning it's bind-mounted to a real folder on disk, or are they all plain Docker-managed volumes with nothing under them?). Write down whatever you find - you'll need it in step 4.

2. **Back up your current compose file, then point this checkout at this fork.** If your directory is a git clone (check with `git status`; if that errors, run `git init && git remote add origin https://github.com/marshalleq/taiga-docker.git` first):

   ```sh
   cp docker-compose.yml docker-compose.yml.bak-$(date +%Y%m%d)
   git remote set-url origin https://github.com/marshalleq/taiga-docker.git
   git fetch origin main
   git checkout origin/main -- docker-compose.yml launch-taiga.sh taiga-manage.sh backup-taiga.sh upgrade-taiga.sh taiga-gateway .github
   ```

   This only touches the files listed on that last line. Your `.env` and anything else in the directory are left exactly as they are. (Add `sudo` in front of each line if your deployment directory is root-owned, as many production installs are.)

3. **Put your customizations back.** If step 1 found a non-default port or bind-mounted volumes, write a `docker-compose.override.yml` with what you found, following **Customizing your deployment** above. Running the plain defaults already? Nothing to do here.

4. **Run the actual upgrade:**

   ```sh
   ./upgrade-taiga.sh
   ```

   This is the same script described in **Upgrading an existing install** below - it checks your running database's real Postgres version, backs it up first if the 12→17 jump applies, migrates it, and brings the whole stack up on the hardened images.

5. **Check it.** Open your site and log in. If anything's wrong: `cp docker-compose.yml.bak-<date> docker-compose.yml && docker compose up -d` gets your old compose file back, and the pre-migration SQL dump `upgrade-taiga.sh` printed the path to in step 4 has your data from right before it touched anything.

### Upgrading an existing install

This fork bumped Postgres 12 → 17 and RabbitMQ 3.8 → 4. A plain `docker compose pull && docker compose up -d` doesn't carry your data across that Postgres major-version jump safely on its own.

Run `./upgrade-taiga.sh` instead of the pull/up above:

```sh
git pull
./upgrade-taiga.sh
```

It checks whether your running database actually needs the jump. If there's nothing to migrate (a fresh install, or you're already current) it just does the normal pull/up. If it does need migrating, it backs your database up to `backups/` first and prints exactly where, then migrates it. RabbitMQ only ever holds in-flight background jobs (emails, websocket events), so it's recreated fresh — nothing durable lives there.

Want a backup without upgrading anything? `./backup-taiga.sh` on its own does just that.

## Getting Started

This section intends to explain how to get Taiga up and running in a simple two steps, using **docker** and **docker compose**.

If you don't have docker installed, please follow installation instructions from [docker.com](https://docs.docker.com/engine/install/) (**version 19.03.0+**)

Additionally, it's necessary to have familiarity with Docker, docker compose and Docker repositories.

> **Note**
> branch `stable` should be used to deploy Taiga in production and `main` branch for development purposes.

### Start the application

```sh
$ ./launch-taiga.sh
```

After some instants, when the application is started you can proceed to create the superuser with the following script:

```sh
$ ./taiga-manage.sh createsuperuser
```

The `taiga-manage.sh` script lets launch manage.py commands on the
back instance:

```sh
$ ./taiga-manage.sh [COMMAND]
```

If you're testing it in your own machine, you can access the application in **http://localhost:9000**. If you're deploying in a server, you'll need to configure hosts and nginx as described later.

![Taiga screenshot](imgs/taiga.jpg)

## Documentation

Currently, we have authored three main documentation hubs:

- **[API](https://docs.taiga.io/api.html)**: Our API documentation and reference for developing from Taiga API.
- **[Documentation](https://docs.taiga.io/)**: If you need to install Taiga on your own server, this is the place to find some guides.
- **[Taiga Community](https://community.taiga.io/)**: This page is intended to be the support reference page for the users.

## Bug reports

If you **find a bug** in Taiga you can always report it:

- in [Taiga issues](https://tree.taiga.io/project/taiga/issues). **This is the preferred way**
- in [Github issues](https://github.com/taigaio/taiga-docker/issues)
- send us a mail to support@taiga.io if is a bug related to [tree.taiga.io](https://tree.taiga.io)
- send us a mail to security@taiga.io if is a **security bug**

One of our fellow Taiga developers will search, find and hunt it as soon as possible.

Please, before reporting a bug, write down how can we reproduce it, your operating system, your browser and version, and if it's possible, a screenshot. Sometimes it takes less time to fix a bug if the developer knows how to find it.

## Community

If you **need help to setup Taiga**, want to **talk about some cool enhancemnt** or you have **some questions**, please go to [Taiga community](https://community.taiga.io/).

If you want to be up to date about announcements of releases, important changes and so on, you can subscribe to our newsletter (you will find it by scrolling down at [https://taiga.io](https://www.taiga.io/)) and follow [@taigaio](https://twitter.com/taigaio) on Twitter.

## Contribute to Taiga

There are many different ways to contribute to Taiga's platform, from patches, to documentation and UI enhancements, just find the one that best fits with your skills. Check out our detailed [contribution guide](https://community.taiga.io/t/how-can-i-contribute/159#code-patches-enhacements-3).

## Code of Conduct

Help us keep the Taiga Community open and inclusive. Please read and follow our [Code of Conduct](https://github.com/taigaio/code-of-conduct/blob/main/CODE_OF_CONDUCT.md).

## License

Every code patch accepted in Taiga codebase is licensed under [MPL 2.0](LICENSE). You must be careful to not include any code that can not be licensed under this license.

Please read carefully [our license](LICENSE) and ask us if you have any questions as well as the [Contribution policy](https://github.com/taigaio/taiga-docker/blob/main/CONTRIBUTING.md).

## Configuration

We've exposed the **Basic configuration** settings in Taiga to an `.env` file. We strongly recommend you to change it, or at least review its content, to avoid using the default values.

Both `docker-compose.yml` and `docker-compose-inits.yml` will read from this file to populate their environment variables, so, initially you don't need to change them. Edit these files just in case you require to enable **Additional customization**, or an **Advanced configuration**.

Refer to these sections for further information.

## Basic Configuration

You will find basic **configuration variables** in the `.env` file. As stated before, we encourage you to edit these values, especially those affecting the security.

### Database settings

These vars are used to create the database for Taiga and connect to it.

```bash
POSTGRES_USER=taiga  # user to connect to PostgreSQL
POSTGRES_PASSWORD=taiga  # database user's password
```

### URLs settings

These vars set where your Taiga instance should be served, and the security protocols to use in the communication layer.

```bash
TAIGA_SCHEME=http  # serve Taiga using "http" or "https" (secured) connection
TAIGA_DOMAIN=localhost:9000  # Taiga's base URL
SUBPATH=""  # it'll be appended to the TAIGA_DOMAIN (use either "" or a "/subpath")
WEBSOCKETS_SCHEME=ws  # events connection protocol (use either "ws" or "wss")
```

The default configuration assumes Taiga is being served in a **subdomain**. For example:

```bash
TAIGA_SCHEME=https
TAIGA_DOMAIN=taiga.mycompany.com
SUBPATH=""
WEBSOCKETS_SCHEME=wss
```

If Taiga is being served in a **subpath**, instead of a subdomain, the configuration should be something like this:

```bash
TAIGA_SCHEME=https
TAIGA_DOMAIN=mycompany.com
SUBPATH="/taiga"
WEBSOCKETS_SCHEME=wss
```

### Secret Key settings

This variable allows you to set the secret key in Taiga, used in the cryptographic signing.

```bash
SECRET_KEY="taiga-secret-key"  # Please, change it to an unpredictable value!
```

### Email Settings

By default, emails will be printed in the standard output (`EMAIL_BACKEND=console`). If you have your own SMTP service, change it to `EMAIL_BACKEND=smtp` and configure the rest of these variables with the values supplied by your SMTP provider:

```bash
EMAIL_BACKEND=console  # use an SMTP server or display the emails in the console (either "smtp" or "console")
EMAIL_HOST=smtp.host.example.com  # SMTP server address
EMAIL_PORT=587   # default SMTP port
EMAIL_HOST_USER=user  # user to connect the SMTP server
EMAIL_HOST_PASSWORD=password  # SMTP user's password
EMAIL_DEFAULT_FROM=changeme@example.com  # email address for the automated emails

# EMAIL_USE_TLS/EMAIL_USE_SSL are mutually exclusive (only set one of those to True)
EMAIL_USE_TLS=True  # use TLS (secure) connection with the SMTP server
EMAIL_USE_SSL=False  # use implicit TLS (secure) connection with the SMTP server
```

### Queue manager settings

These variables are used to leave messages in the rabbitmq services.

```bash
RABBITMQ_USER=taiga  # user to connect to RabbitMQ
RABBITMQ_PASS=taiga  # RabbitMQ user's password
RABBITMQ_VHOST=taiga  # RabbitMQ container name
RABBITMQ_ERLANG_COOKIE=secret-erlang-cookie  # unique value shared by any connected instance of RabbitMQ
```

### Attachments settings

You can configure how long the attachments will be accessible by changing the token expiration timer. After that amount of seconds the token will expire, but you can always get a new attachment url with an active token.

```bash
ATTACHMENTS_MAX_AGE=360  # token expiration date (in seconds)
```

### Telemetry Settings

Telemetry anonymous data is collected in order to learn about the use of Taiga and improve the platform based on real scenarios. You may want to enable this to help us shape future Taiga.

```bash
ENABLE_TELEMETRY=True
```

You can opt out by setting this variable to False. By default, it's True.

## Additional customization

All these customization options are by default disabled and require you to edit `docker-compose.yml`.

You should add the corresponding environment variables in the proper services (or in `&default-back-environment` group) with a valid value in order to enable them. Please, do not modify it unless you know what you’re doing.

### Session cookies in Django Admin

Taiga doesn't use session cookies in its API as it stateless. However, the Django Admin (`/admin/`) uses session cookie for authentication. By default, Taiga is configured to work behind HTTPS. If you're using HTTP (despite the strong recommendations against it), you'll need to configure the following environment variables so you can access the Admin:

Add to `&default-back-environment` environments
```yml
SESSION_COOKIE_SECURE: "False"
CSRF_COOKIE_SECURE: "False"
```

More info about those variables can be found [here](https://docs.djangoproject.com/en/3.1/ref/settings/#csrf-cookie-secure).

### Public registration

Public registration is disabled by default. If you want to allow a public register, you have to enable public registration on both, frontend and backend.

> **Note**
> Be careful with the upper and lower case in these settiings. We will use 'True' for the backend and 'true' for the frontend (this is not a typo, otherwise it won't work).


Add to `&default-back-environment` environments
```yml
PUBLIC_REGISTER_ENABLED: "True"
```

Add to `taiga-front` service environments
```yml
PUBLIC_REGISTER_ENABLED: "true"
```

> **Important**:
>
> Taiga (in its default configuration) disables both Gitlab or Github oauth buttons whenever the public registration option hasn't been activated. To be able to use Github/Gitlab login/registration, make sure you have public registration activated on your Taiga instance.

### GitHub OAuth login

Used for login with Github. This feature is disabled by default.

Follow the documentation ([GitHub - Creating an OAuth App](https://docs.github.com/en/apps/oauth-apps/building-oauth-apps/creating-an-oauth-app)) in Github, when save application Github displays the ID and Secret.

> **Note**
> Be careful with the upper and lower case in these settiings. We will use 'True' for the backend and 'true' for the frontend (this is not a typo, otherwise it won't work).

> **Note**
> `GITHUB_API_CLIENT_ID / GITHUB_CLIENT_ID` should have the same value.


Add to `&default-back-environment` environments
```yml
ENABLE_GITHUB_AUTH: "True"
GITHUB_API_CLIENT_ID: "github-client-id"
GITHUB_API_CLIENT_SECRET: "github-client-secret"
PUBLIC_REGISTER_ENABLED: "True"
```

Add to `taiga-front` service environments
```yml
ENABLE_GITHUB_AUTH: "true"
GITHUB_CLIENT_ID: "github-client-id"
PUBLIC_REGISTER_ENABLED: "true"
````

### Gitlab OAuth login

Used for login with GitLab. This feature is disabled by default.

Follow the documentation ([Configure GitLab as an OAuth 2.0 authentication identity provider](https://docs.gitlab.com/ee/integration/oauth_provider.html)) in Gitlab to get the _gitlab-client-id_ and the _gitlab-client-secret_.

> **Note**
> Be careful with the upper and lower case in these settiings. We will use 'True' for the backend and 'true' for the frontend (this is not a typo, otherwise it won't work).

> **Note**
> `GITLAB_API_CLIENT_ID / GITLAB_CLIENT_ID` and `GITLAB_URL` should have the same value.

Add to `&default-back-environment` environments
```yml
ENABLE_GITLAB_AUTH: "True"
GITLAB_API_CLIENT_ID: "gitlab-client-id"
GITLAB_API_CLIENT_SECRET: "gitlab-client-secret"
GITLAB_URL: "gitlab-url"
PUBLIC_REGISTER_ENABLED: "True"
```

Add to `taiga-front` service environments
```yml
ENABLE_GITLAB_AUTH: "true"
GITLAB_CLIENT_ID: "gitlab-client-id"
GITLAB_URL: "gitlab-url"
PUBLIC_REGISTER_ENABLED: "true"
```

### Slack integration

Enable Slack integration in your Taiga instance. This feature is disabled by default.

> **Note**
> Be careful with the upper and lower case in these settiings. We will use 'True' for the backend and 'true' for the frontend (this is not a typo, otherwise it won't work).

Add to `&default-back-environment` environments
```yml
ENABLE_SLACK: "True"
```

Add to `taiga-front` service environments
```yml
ENABLE_SLACK: "true"
```

### GitHub importer

Activating this feature, you will be able to import projects from GitHub.

Follow this documentation ([GitHub - Creating an OAuth App](https://docs.github.com/en/apps/oauth-apps/building-oauth-apps/creating-an-oauth-app)) to obtain the _client id_ and the _client secret_ from GitHun.

> **Note**
> Be careful with the upper and lower case in these settiings. We will use 'True' for the backend and 'true' for the frontend (this is not a typo, otherwise it won't work).

Add to `&default-back-environment` environments
```yml
ENABLE_GITHUB_IMPORTER: "True"
GITHUB_IMPORTER_CLIENT_ID: "client-id-from-github"
GITHUB_IMPORTER_CLIENT_SECRET: "client-secret-from-github"
```

Add to `taiga-front` service environments
```yml
ENABLE_GITHUB_IMPORTER: "true"
```

### Jira Importer

Activating this feature, you will be able to import projects from Jira.

Follow this documentation ([Jira - OAuth 1.0a for REST APIs](https://developer.atlassian.com/cloud/jira/platform/jira-rest-api-oauth-authentication/)) to obtain the _consumer key_ and the _public/private certificate key_.


> **Note**
> Be careful with the upper and lower case in these settiings. We will use 'True' for the backend and 'true' for the frontend (this is not a typo, otherwise it won't work).

Add to `&default-back-environment` environments
```yml
ENABLE_JIRA_IMPORTER: "True"
JIRA_IMPORTER_CONSUMER_KEY: "consumer-key-from-jira"
JIRA_IMPORTER_CERT: "cert-from-jira"
JIRA_IMPORTER_PUB_CERT: "pub-cert-from-jira"
```

Add to `taiga-front` service environments
```yml
ENABLE_JIRA_IMPORTER: "true"
```

### Trello importer

Activating this feature, you will be able to import projects from Trello.

For configure Trello, you have two options:
- go to [https://trello.com/app-key](https://trello.com/app-key) (you must login first) and obtaing your development _API key_ and your _secret key_.
- or with the new method, [create a new Power-Up](https://developer.atlassian.com/cloud/trello/guides/rest-api/api-introduction/#managing-your-api-key) and generate an _API key_ and a _secret key_

> **Note**
> Be careful with the upper and lower case in these settiings. We will use 'True' for the backend and 'true' for the frontend (this is not a typo, otherwise it won't work).

Add to `&default-back-environment` environments
```yml
ENABLE_TRELLO_IMPORTER: "True"
TRELLO_IMPORTER_API_KEY: "api-key-from-trello"
TRELLO_IMPORTER_SECRET_KEY: "secret-key-from-trello"
```

Add to `taiga-front` service environments
```yml
ENABLE_TRELLO_IMPORTER: "true"
```

## Advanced configuration

The advanced configuration **will ignore** the environment variables in `docker-compose.yml` or `docker-compose-inits.yml`. Skip this section if you're using env vars.

It requires you to map the configuration files of `taiga-back` and `taiga-front` services to local files in order to unlock further configuration options.

**Map a `config.py` file**

From [taiga-back](https://github.com/taigaio/taiga-back) download the file `settings/config.py.prod.example` and rename it:

```bash
mv settings/config.py.prod.example settings/config.py
```

Edit `config.py` with your own configuration:

- Taiga secret key: **it's important** to change it. It must have the same value as the secret key in `taiga-events` and `taiga-protected`
- Taiga urls: configure where Taiga would be served using `TAIGA_URL`, `SITES` and `FORCE_SCRIPT_NAME` (see examples below)
- Connection to PostgreSQL; check `DATABASES` section in the file
- Connection to RabbitMQ for `taiga-events`; check "EVENTS" section in the file
- Connection to RabbitMQ for `taiga-async`; check "TAIGA ASYNC" section in the file
- Credentials for email; check "EMAIL" section in the file
- Enable/disable anonymous telemetry; check "TELEMETRY" section in the file

Example to configure Taiga in **subdomain**:
```python
TAIGA_SITES_SCHEME = "https"
TAIGA_SITES_DOMAIN = "taiga.mycompany.com"
FORCE_SCRIPT_NAME = ""
```

Example to configure Taiga in **subpath**:
```python
TAIGA_SITES_SCHEME = "https"
TAIGA_SITES_DOMAIN = "taiga.mycompany.com"
FORCE_SCRIPT_NAME = "/taiga"
```

Check as well the rest of the configuration if you need to enable some advanced features.

Map the file into `/taiga-back/settings/config.py`. Have in mind that you have to map it both in `docker-compose.yml` and `docker-compose-inits.yml`. You can check the `x-volumes` section in docker-compose.yml with an example.

**Map a `conf.json` file**

From [taiga-front](https://github.com/taigaio/taiga-front) download the file `dist/conf.example.json` and rename it:

```bash
mv dist/conf.example.json dist/conf.json
```

Edit it with your own configuration:

- Taiga urls: configure where Taiga would be served using `api`, `eventsUrl` and `baseHref` (see examples below)

Example of `conf.json` to serve Taiga in a **subdomain**:
```json
{
    "api": "https://taiga.mycompany.com/api/v1/",
    "eventsUrl": "wss://taiga.mycompany.com/events",
    "baseHref": "/",
```

Example of `conf.json` to serve Taiga in **subpath**:
```json
{
    "api": "https://mycompany.com/taiga/api/v1/",
    "eventsUrl": "wss://mycompany.com/taiga/events",
    "baseHref": "/taiga/",
```

Check as well the rest of the configuration if you need to enable some advanced features.

Map the file into `/taiga-front/dist/config.py`.

## Configure an admin user

```bash
$ docker compose up -d

$ docker compose -f docker-compose.yml -f docker-compose-inits.yml run --rm taiga-manage createsuperuser
```

## Up and running

Once everything has been installed, launch all the services and check the result:

```bash
$ docker compose up -d
```

## Configure the proxy

Your host configuration needs to make a proxy to `http://localhost:9000`.

If Taiga is being served in a **subdomain**:
```
  server {
      server_name taiga.mycompany.com;

      location / {
        proxy_set_header Host $http_host;
        proxy_set_header X-Real-IP $remote_addr;
        proxy_set_header X-Scheme $scheme;
        proxy_set_header X-Forwarded-Proto $scheme;
        proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
        proxy_redirect off;
        proxy_pass http://localhost:9000/;
      }

      # Events
      location /events {
        proxy_pass http://localhost:9000/events;
        proxy_http_version 1.1;
        proxy_set_header Upgrade $http_upgrade;
        proxy_set_header Connection "upgrade";
        proxy_set_header Host $host;
        proxy_connect_timeout 7d;
        proxy_send_timeout 7d;
        proxy_read_timeout 7d;
      }

      # TLS: Configure your TLS following the best practices inside your company
      # Logs and other configurations
  }
```

If Taiga is being served in a **subpath** instead of a subdomain, the configuration should be something like:
```
server {
  server_name mycompany.com;

  location /taiga/ {
    proxy_set_header Host $http_host;
    proxy_set_header X-Real-IP $remote_addr;
    proxy_set_header X-Scheme $scheme;
    proxy_set_header X-Forwarded-Proto $scheme;
    proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
    proxy_redirect off;
    proxy_pass http://localhost:9000/;
  }

  # Events
  location /taiga/events {
    proxy_pass http://localhost:9000/events;
    proxy_http_version 1.1;
    proxy_set_header Upgrade $http_upgrade;
    proxy_set_header Connection "upgrade";
    proxy_set_header Host $host;
    proxy_connect_timeout 7d;
    proxy_send_timeout 7d;
    proxy_read_timeout 7d;
  }

  # TLS: Configure your TLS following the best practices inside your company
  # Logs and other configurations
}
```

## Change between subpath and subdomain

If you're changing Taiga configuration from default subdomain (https://taiga.mycompany.com) to subpath (http://mycompany.com/subpath) or vice versa, on top of adjusting the configuration as said above, you should consider changing the TAIGA_SECRET_KEY so the refresh works properly for the end user.
