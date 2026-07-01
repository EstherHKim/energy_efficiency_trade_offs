#!/usr/bin/env bash
# Version A — POLLING. Deploys petstore-polling.war and starts WildFly on the
# default (standalone) profile. Fulfilment is driven by a DB polling timer, so no
# messaging subsystem is required.
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
JBOSS_HOME="${JBOSS_HOME:-$HERE/../petstore_legacy/wildfly}"
WAR="$HERE/petstore_polling/target/petstore-polling.war"

# WildFly 10.1 cannot boot on JDK 9+ (module access errors). Pin Java 8.
# Override by exporting PETSTORE_JAVA8_HOME to your own Java 8 install.
export JAVA_HOME="${PETSTORE_JAVA8_HOME:-$HOME/.sdkman/candidates/java/8.0.432-tem}"
export JAVA="$JAVA_HOME/bin/java"
[ -x "$JAVA" ] || { echo "Java 8 not found at $JAVA — set PETSTORE_JAVA8_HOME"; exit 1; }

# Experimental knob: how often the timer scans the DB for PENDING orders (ms).
export PETSTORE_POLL_INTERVAL_MS="${PETSTORE_POLL_INTERVAL_MS:-1000}"
# Experimental knob: CPU work performed per order (held equal across versions).
export PETSTORE_WORK_ITERATIONS="${PETSTORE_WORK_ITERATIONS:-50000}"

[ -f "$WAR" ] || { echo "WAR not found: $WAR  (run: cd petstore_polling && mvn package)"; exit 1; }

DEPLOY="$JBOSS_HOME/standalone/deployments"
echo "==> Deploying $(basename "$WAR")  (poll interval=${PETSTORE_POLL_INTERVAL_MS}ms, work=${PETSTORE_WORK_ITERATIONS})"
rm -f "$DEPLOY/petstore-event.war"*                                  # avoid running both at once
# The legacy applicationPetstore.war shares the same persistence unit / ExampleDS
# and would collide ("Table CATEGORY already exists"). Stash it aside while we run.
if ls "$DEPLOY"/applicationPetstore.war* >/dev/null 2>&1; then
   mkdir -p "$HERE/.legacy_stash"
   mv "$DEPLOY"/applicationPetstore.war* "$HERE/.legacy_stash/" 2>/dev/null
   echo "    (moved legacy applicationPetstore.war to .legacy_stash/ to avoid DB collision)"
fi
cp "$WAR" "$DEPLOY/"

# Record the knobs this server was ACTUALLY launched with, so a separate
# measurement shell (Terminal B) can log them in meta.json instead of guessing.
# One server runs at a time, so a single marker (overwritten each start) is fine.
cat > "$HERE/.server_runtime.json" <<EOF
{"context":"petstore-polling","profile":"standalone.xml",
 "jms_persistent":"NA",
 "poll_interval_ms":"${PETSTORE_POLL_INTERVAL_MS}",
 "work_iterations":${PETSTORE_WORK_ITERATIONS},
 "started":"$(date -Iseconds)","launch_pid":$$}
EOF

echo "==> Starting WildFly (standalone profile) — context root: /petstore-polling"
echo "    REST base: http://localhost:8080/petstore-polling/rest/orders"
echo "    runtime marker: $HERE/.server_runtime.json (poll_interval_ms=${PETSTORE_POLL_INTERVAL_MS})"
exec "$JBOSS_HOME/bin/standalone.sh" -b 0.0.0.0
