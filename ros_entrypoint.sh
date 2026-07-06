#!/bin/bash
set -e
source /opt/ros/humble/setup.bash
# workspace overlay（realsense2_camera 等）
if [ -f /opt/ros/lips_amr_ws/install/setup.bash ]; then
    source /opt/ros/lips_amr_ws/install/setup.bash
fi
exec "$@"
