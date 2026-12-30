# One image that describes a whole release. Deploying is naming its digest.
# docker build -f infra/stack/release.Dockerfile <folder with these files and images.env>
FROM scratch
COPY compose.yml settings.txt images.env before-deploy.sh check.sh backup.sh restore.sh /
CMD ["none"]
