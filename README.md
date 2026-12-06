# CI Deployer

Redeploy services in a Docker Swarm stack from GitLab CI. The script uses the Portainer API to find the target environment and stack, refresh each service image by tag and wait for its rollout. A paused update, rollback or timeout fails the job.

## Build the deployer image

Mirror this repository into a GitLab project with the Container Registry enabled. Its `.gitlab-ci.yml` builds the included Dockerfile and pushes the image to that project's registry. The build job needs a runner with access to a Docker daemon. The supplied configuration expects the socket at `/var/run/docker.sock`.

The pipeline tags the image with the commit SHA and short SHA. A default-branch build also updates `latest`, and a Git tag produces the corresponding image tag.

## Deploy an application

In the application project, set these GitLab CI/CD variables before starting the pipeline.

| Variable | Value |
| --- | --- |
| `CI_DEPLOYER_IMAGE` | Full registry path of the image built by your mirror, including its tag or digest. The runner must be able to pull it before the job starts. |
| `PORTAINER_URL` | Base URL of your Portainer instance. The deploy runner must be able to reach it. |
| `PORTAINER_API_TOKEN` | Masked CI/CD variable holding a Portainer token permitted to update the target services. |
| `PORTAINER_ENVIRONMENT_NAME` | Name of the target environment in Portainer. |
| `STACK_NAME` | Name of an existing Swarm stack. May also be set per job. |

Include the template from your GitLab mirror. Replace `example-group/ci-deployer` and `main` with your project path and ref, and add `deploy-by-manual` to the application's existing stages.

```yaml
include:
  - project: example-group/ci-deployer
    ref: main
    file: /templates/deploy-portainer.yml

stages:
  - deploy-by-manual

redeploy:
  extends: .portainer_deploy_manual
```

Start `redeploy` manually. By default it refreshes all services in the stack. Set `DEPLOY_SERVICES` to a space-separated list of service names to limit the update. The job uses runners available to your project. Set `tags` on the job if it needs a particular runner.

`DEPLOY_WAIT_TIMEOUT_SECONDS` defaults to `600`, `DEPLOY_WAIT_INTERVAL_SECONDS` to `5`, and `DEPLOY_BATCH_SIZE` to `1`.

## Optional Telegram notifications

Include `/templates/telegram-notify.yml` from the same mirror and extend `.telegram_notify_success` or `.telegram_notify_deploy_success` in a job. Set the job's stage to run after the build or deployment. Supply `TELEGRAM_BOT_TOKEN` as a masked variable and `TELEGRAM_CHAT_ID` as the destination. If either is missing, the template skips the notification.
