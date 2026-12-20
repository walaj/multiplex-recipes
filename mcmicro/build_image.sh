#!/bin/bash
# Startup script of the image-builder VM (see `mcmicro_spot.sh image`).
# Installs Docker, Java, aria2 and a pinned Nextflow, pulls a pinned MCMICRO
# revision, runs exemplar-001 end to end (which pulls the module containers of
# that revision and proves the combination works), pulls any extra containers,
# writes MCMICRO_IMAGE_BUILD_OK or MCMICRO_IMAGE_BUILD_FAILED to the bucket object
# named by the `result-url` metadata, and powers off. Full log: /var/log/mcmicro_build.log.
set -uo pipefail
exec > >(tee -a /var/log/mcmicro_build.log /dev/ttyS0) 2>&1
md() { curl -sf -H Metadata-Flavor:Google "http://metadata.google.internal/computeMetadata/v1/instance/attributes/$1"; }
[[ -f /opt/mcmicro_env ]] && { echo "already built"; exit 0; }
NXF_VER=$(md nxf-ver); MCMICRO_REV=$(md mcmicro-rev); EXTRA=$(md extra-containers); RESULT=$(md result-url)
result() { echo "$*"; echo "$*" | gcloud storage cp -q - "$RESULT"; }
fail() { result "MCMICRO_IMAGE_BUILD_FAILED: $*"; sleep 5; poweroff; exit 1; }

export DEBIAN_FRONTEND=noninteractive HOME=/root NXF_HOME=/opt/nxf NXF_VER
apt-get update -q && apt-get install -y -q docker.io openjdk-17-jre-headless aria2 curl git time || fail apt
systemctl enable --now docker || fail docker
curl -fsSL -o /usr/local/bin/nextflow "https://github.com/nextflow-io/nextflow/releases/download/v$NXF_VER/nextflow" ||
  curl -fsSL -o /usr/local/bin/nextflow https://get.nextflow.io || fail "nextflow download"
chmod 755 /usr/local/bin/nextflow
nextflow -version | grep -q "version $NXF_VER" || fail "nextflow is not $NXF_VER"
nextflow pull labsyspharm/mcmicro -r "$MCMICRO_REV" || fail "mcmicro pull"

T=/opt/selftest; mkdir -p $T && cd $T
nextflow run labsyspharm/mcmicro/exemplar.nf -r "$MCMICRO_REV" --name exemplar-001 --path $T -ansi-log false || fail "exemplar download"
nextflow run labsyspharm/mcmicro -r "$MCMICRO_REV" --in $T/exemplar-001 -ansi-log false || fail "exemplar run"
n=$(cat $T/exemplar-001/quantification/*.csv | wc -l); (( n > 1000 )) || fail "exemplar produced $n rows"
for c in $EXTRA; do docker pull -q "$c" || fail "pull $c"; done
rm -rf $T/work $T/.nextflow* $T/exemplar-001/raw $T/exemplar-001/illumination $T/exemplar-001/registration

cat > /opt/mcmicro_env <<EOF
HOME=/root
NXF_HOME=/opt/nxf
NXF_VER=$NXF_VER
NXF_OFFLINE=true
MCMICRO_REV=$MCMICRO_REV
EOF
docker images --format '{{.Repository}}:{{.Tag}}  {{.Size}}'
result "MCMICRO_IMAGE_BUILD_OK mcmicro=$MCMICRO_REV nextflow=$NXF_VER selftest_rows=$n"
sync; sleep 5; poweroff
