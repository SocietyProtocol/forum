#!/bin/bash
# stack-release.sh staging                  pushes the images of stack-build.sh and a release image that names their
#                                           digests, deploys that release to staging and marks it as tested there
# stack-release.sh production [sha256:<…>]  deploys the release that ran on staging with exactly the files of this
#                                           commit, or the given one. Nothing is built again.
# Needs AWS_REGION and AWS_ACCOUNT_ID, and a GitHub job that may ask for an identity token.
set -euo pipefail
cd "$(dirname "$0")/../.."
env=${1:-} release=${2:-}
[[ $env == staging && -z $release || $env == production && $release =~ ^(sha256:[0-9a-f]{64})?$ ]] ||
  { echo 'Usage: stack-release.sh staging | production [sha256:<digest of a release that ran on staging>]' >&2; exit 2; }
: "${AWS_REGION:?is missing in the variables of this repo}" "${AWS_ACCOUNT_ID:?is missing in the secrets of this repo}"
export AWS_REGION
account_registry=$AWS_ACCOUNT_ID.dkr.ecr.$AWS_REGION.amazonaws.com
registry=$account_registry/outpost/forum

# Swaps the job's GitHub identity for an hour with the deploy role. No action from someone else sees the token.
AWS_WEB_IDENTITY_TOKEN_FILE=$(mktemp)
export AWS_WEB_IDENTITY_TOKEN_FILE AWS_ROLE_ARN=arn:aws:iam::$AWS_ACCOUNT_ID:role/outpost-$env-forum-deploy
sign_in() {
  rm -rf ~/.aws/cli/cache # or it goes on with the hour that has already begun
  curl --fail --silent --show-error --max-time 30 --header "Authorization: Bearer $ACTIONS_ID_TOKEN_REQUEST_TOKEN" \
    "$ACTIONS_ID_TOKEN_REQUEST_URL&audience=sts.amazonaws.com" | jq --raw-output --exit-status .value > "$AWS_WEB_IDENTITY_TOKEN_FILE" &&
    aws ecr get-login-password | docker login --username AWS --password-stdin "$account_registry" > /dev/null &&
    signed_in=$SECONDS
}
sign_in

files=files-$(git rev-parse 'HEAD^{tree}') # the same for a merge that changes nothing
in_store() { # in_store <tag>: the release with this mark, or nothing
  local answer
  if answer=$(aws ecr describe-images --repository-name outpost/forum/release --image-ids "imageTag=$1" \
    --query 'imageDetails[0].imageDigest' --output text 2>&1); then
    echo "$answer"
  elif [[ $answer != *ImageNotFoundException* ]]; then
    echo "$answer" >&2
    return 1
  fi
}

if [[ $env == staging ]]; then
  tag=${GITHUB_SHA::12}-$GITHUB_RUN_ID-$GITHUB_RUN_ATTEMPT # a tag cannot be used twice
  push() { # push <service>: prints the pushed image with its digest
    docker tag "forum-$1:build" "$registry/$1:$tag"
    docker push --quiet "$registry/$1:$tag" > /dev/null
    docker image inspect --format '{{range .RepoDigests}}{{println .}}{{end}}' "$registry/$1:$tag" | grep "^$registry/$1@"
  }
  for service in forum postgres; do
    image=$(push "$service")
    echo "${service^^}_IMAGE=$image"
  done > infra/stack/images.env
  docker build --quiet --platform linux/amd64 --file infra/stack/release.Dockerfile --tag forum-release:build infra/stack > /dev/null
  release=$(push release)
  release=${release#*@}
  # shellcheck disable=SC2016 # the backticks are Markdown
  printf 'Release for production, once staging looks right:\n\n```\n%s\n```\n' "$release" >> "$GITHUB_STEP_SUMMARY"
else
  if [[ -z $release ]]; then
    for _ in {1..40}; do # its deploy to staging may still be running
      release=$(in_store "$files")
      [[ -z $release ]] || break
      sleep 30
    done
    [[ -n $release ]] || {
      echo 'No release with exactly these files ran on staging. When its deploy is green there: Actions > Run workflow, on main.' >&2
      exit 1
    }
  fi
  sign_in # a full hour for the deploy, also after the wait
  [[ $(in_store "on-staging-${release#sha256:}") == "$release" ]] || { echo 'This release never ran on staging.' >&2; exit 1; }
fi

server=$(aws ec2 describe-instances --output text --query 'Reservations[].Instances[].InstanceId' --filters \
  "Name=tag:Name,Values=outpost-$env-$([[ $env == staging ]] && echo all || echo forum)" \
  'Name=instance-state-name,Values=pending,running,stopping,stopped')
[[ $server =~ ^i-[0-9a-f]+$ ]] || { echo "There is not exactly one server for the forum in $env" >&2; exit 1; }
echo "::add-mask::$server"
# The staging server sleeps when nobody needs it, and takes no command until it is awake.
if [[ $env == staging ]]; then
  for _ in {1..12}; do aws ec2 start-instances --instance-ids "$server" > /dev/null && break; sleep 10; done
fi
id=
for _ in {1..30}; do
  id=$(aws ssm send-command --document-name "outpost-$env-forum-deploy" --instance-ids "$server" \
    --timeout-seconds 300 --parameters "release=$release" --query Command.CommandId --output text) && break
  sleep 10
done
[[ -n $id ]] || { echo 'The server took no command.' >&2; exit 1; }

# The server has 5 minutes to take the command, and AWS ends a deploy after 75 minutes at the latest. This waits longer,
# so that the run shows how it ended.
end=$((SECONDS + 85 * 60)) status=Pending failures=0 problem=$(mktemp)
while [[ $status =~ ^(Pending|InProgress|Delayed|Cancelling)$ ]]; do
  ((SECONDS < end)) || { echo 'Still no end after 85 minutes. How the deploy stands is in AWS, under Run Command.' >&2; exit 1; }
  sleep 5
  ((SECONDS - signed_in < 45 * 60)) || sign_in || true # tries again at the next round
  if answer=$(aws ssm get-command-invocation --command-id "$id" --instance-id "$server" \
    --query '[Status, StandardOutputContent, StandardErrorContent]' --output json 2> "$problem"); then
    status=$(jq -r '.[0]' <<< "$answer") failures=0
  elif ((++failures == 20)); then
    cat "$problem" >&2
    echo 'AWS does not say how the deploy stands. It may still be running: see AWS, under Run Command.' >&2
    exit 1
  fi
done
# Anyone can read this log, so it shows only the last line of the server's answer.
jq -r '.[1:][] | rtrimstr("\n") | split("\n") | last // empty' <<< "$answer"
[[ $status == Success ]] || { echo "Deploy ended with: $status. The full answer is in AWS, under Run Command." >&2; exit 1; }

# "live" keeps an image in the store while it runs. "on-staging" lets a release into production,
# "files" finds it for a push to main.
mark() { docker buildx imagetools create --prefer-index=false --tag "${1%@*}:$2" "$1" > /dev/null; }
box=$(docker create --quiet "$registry/release@$release" none)
images=$(docker cp "$box:/images.env" - | tar --extract --to-stdout | cut -d= -f2)
docker rm "$box" > /dev/null
for image in $images "$registry/release@$release"; do mark "$image" "live-$env"; done
if [[ $env == staging ]]; then
  mark "$registry/release@$release" "on-staging-${release#sha256:}"
  # A mark cannot move. A second run with the same files keeps the first release, which ran on staging too.
  [[ -n $(in_store "$files") ]] || mark "$registry/release@$release" "$files"
fi
[[ $env != production ]] || echo "On production: \`$release\`" >> "$GITHUB_STEP_SUMMARY"
