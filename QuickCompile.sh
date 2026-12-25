```bash
#!/bin/bash

# MetalRT Quick Build Announcer
# Incremental build — no unnecessary clean

MESSAGES=(
    "starting engine (I hope)"
    "polishing smth"
    "calculating like 47 million rays..."
    "Asking Metal to stop crashing :<"
    "begging metalrender to fix its FPS"
    "checking if Metal Ray Tracing is even workin."
    "Almost there... probably..."
    "entering the Metalrender dimension"
)

echo ""
echo "========================================"
echo "       METALRT QUICK COMPILER"
echo "========================================"
echo ""
echo "[MetalRT] Starting..."
echo "[MetalRT] If you mac burns into ash its not my fault :>"
echo ""

./gradlew clean build --no-daemon -Dorg.gradle.jvmargs= --console=plain &
BUILD_PID=$!

INDEX=0

while kill -0 "$BUILD_PID" 2>/dev/null; do
    MESSAGE="${MESSAGES[$INDEX]}"
    echo "[MetalRT] $MESSAGE"
    INDEX=$(( (INDEX + 1) % ${#MESSAGES[@]} ))
    sleep 4
done

wait "$BUILD_PID"
RESULT=$?

echo ""
echo "========================================"

if [ $RESULT -eq 0 ]; then
    echo "[MetalRT] BUILD SUCCESSFUL!"
    echo "[MetalRT] The pixels have been manufactured."
    echo "[MetalRT] Your Mac lives to render another day."
else
    echo "[MetalRT] BUILD FAILED!"
    echo "[MetalRT] Usagi is coming to eat your fridge in 3 days."
    echo "[MetalRT] Check the Gradle errors above."
fi

echo "========================================"
echo ""

exit $RESULT
```
