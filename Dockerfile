# syntax=docker/dockerfile:1
# LIPSedge AMR image (ROS 2 Humble) — multi-arch: amd64 + arm64/Jetson
#
ARG BASE_IMAGE=dustynv/ros:humble-desktop-l4t-r36.4.0
FROM ${BASE_IMAGE}

# buildx provides TARGETARCH automatically (amd64 / arm64); inside RUN we rely on dpkg --print-architecture instead.
ARG TARGETARCH

ENV DEBIAN_FRONTEND=noninteractive
SHELL ["/bin/bash", "-lc"]

ARG WS=/opt/ros/lips_amr_ws

# 0) Refresh the expired ROS 2 apt signing key (OSRF renewed the same key F42ED6FBAB17C654).
#    The old key baked into the base image has expired -> apt-get update reports
#    "EXPKEYSIG / not signed" against packages.ros.org. apt can read an ASCII-armored
#    keyring directly, so use wget to overwrite the base image's signed-by keyring with
#    the renewed ros.key (falls back to the standard path if not detected).
RUN set -eu; \
    keyring="$(grep -rhoE 'signed-by=[^] ]+' /etc/apt/sources.list /etc/apt/sources.list.d/ 2>/dev/null | head -n1 | cut -d= -f2)"; \
    keyring="${keyring:-/usr/share/keyrings/ros-archive-keyring.gpg}"; \
    wget -qO "$keyring" https://raw.githubusercontent.com/ros/rosdistro/master/ros.key; \
    echo "[ros-key] refreshed keyring at: $keyring"

# 1) ROS 2 Humble is already in the base image; add colcon and other tools.
RUN apt-get update && apt-get install -y --no-install-recommends \
        python3-colcon-common-extensions \
        usbutils \
        ros-humble-rviz2 \
        ros-humble-ros2cli-common-extensions \
        ros-humble-std-srvs && \
    rm -rf /var/lib/apt/lists/*


# 2) Install the LIPSedge librealsense2 SDK (pick the deb by container arch; deps resolved by apt).
# The build context must contain librealsense2z-lipsedge-amd64.deb and/or -arm64.deb (see README).
COPY docker/librealsense2z-lipsedge-*.deb /tmp/debs/
RUN arch="$(dpkg --print-architecture)" && \
    deb="/tmp/debs/librealsense2z-lipsedge-${arch}.deb" && \
    if [ ! -f "$deb" ]; then echo "[ERROR] SDK deb for $arch not found: $deb" >&2; ls -l /tmp/debs >&2; exit 1; fi && \
    apt-get update && \
    apt-get install -y --no-install-recommends "$deb" && \
    rm -rf /tmp/debs /var/lib/apt/lists/* && \
    ldconfig

# 3) network.json: override the deb defaults with our contents; device IP is overridden at runtime via AE4_DEVICE_IP.
COPY docker/network.json /usr/local/bin/network.json

# 1. Install Dependencies (mirrors amr_tools/README.md "1. Install Dependencies")
# Note: do NOT install apt's libopencv-dev. The dustynv L4T base image already ships a
# CUDA-enabled OpenCV (installed via the opencv-dev deb, headers under /usr/include/opencv4),
# and this file later builds its own into /opt/opencv-cuda. Installing the apt version would
# fight the base's opencv-dev over /usr/include/opencv4/... files (dpkg conflict); force-overwrite
# would also replace the base's CUDA build with a non-CUDA one, so we skip it entirely.
RUN apt-get update && apt-get install -y --no-install-recommends \
        build-essential cmake git wget \
        libqt5svg5-dev qtbase5-dev \
        libboost-all-dev \
        libeigen3-dev \
        zlib1g-dev \
        libsqlite3-dev \
        libpcl-dev \
        ros-humble-diagnostic-updater ros-humble-pcl-ros \
        ros-humble-libg2o && \
    rm -rf /var/lib/apt/lists/*

# CUDA toolkit (building CUDA-enabled OpenCV needs nvcc)
#   - amd64: install cuda-toolkit-12-6 from the NVIDIA ubuntu repo and create the /usr/local/cuda symlink.
#   - arm64/Jetson: CUDA is provided by the L4T base, skip installation (symlink already exists).
RUN if [ "$(dpkg --print-architecture)" = "amd64" ]; then \
        wget -qO /tmp/cuda-keyring.deb \
            https://developer.download.nvidia.com/compute/cuda/repos/ubuntu2204/x86_64/cuda-keyring_1.1-1_all.deb && \
        dpkg -i /tmp/cuda-keyring.deb && rm /tmp/cuda-keyring.deb && \
        apt-get update && apt-get install -y --no-install-recommends cuda-toolkit-12-6 && \
        ln -sf /usr/local/cuda-12.6 /usr/local/cuda && \
        rm -rf /var/lib/apt/lists/*; \
    else \
        echo "[arm64/Jetson] CUDA provided by L4T base, skipping cuda-toolkit install"; \
        test -d /usr/local/cuda || ln -sf "$(ls -d /usr/local/cuda-* 2>/dev/null | head -1)" /usr/local/cuda; \
    fi

# 2. Build with CUDA-enabled OpenCV (opencv + opencv_contrib 4.10.0 -> /opt/opencv-cuda)
# If CUDA_ARCH_BIN is empty it is chosen by arch: amd64=8.9 (RTX 4060), arm64=8.7 (Jetson Orin);
# override with --build-arg CUDA_ARCH_BIN=<cc> when changing GPU/board (Xavier=7.2).
ARG OPENCV_VERSION=4.10.0
ARG CUDA_ARCH_BIN=
ENV PATH=/usr/local/cuda/bin:${PATH}
RUN arch_bin="${CUDA_ARCH_BIN:-$([ "$(dpkg --print-architecture)" = "arm64" ] && echo 8.7 || echo 8.9)}" && \
    rm -rf /tmp/opencv /tmp/opencv_contrib && \
    git clone --depth 1 --branch ${OPENCV_VERSION} https://github.com/opencv/opencv.git /tmp/opencv && \
    git clone --depth 1 --branch ${OPENCV_VERSION} https://github.com/opencv/opencv_contrib.git /tmp/opencv_contrib && \
    cmake -S /tmp/opencv -B /tmp/opencv/build \
        -DCMAKE_BUILD_TYPE=Release \
        -DCMAKE_INSTALL_PREFIX=/opt/opencv-cuda \
        -DOPENCV_EXTRA_MODULES_PATH=/tmp/opencv_contrib/modules \
        -DWITH_CUDA=ON -DWITH_CUBLAS=ON -DCUDA_FAST_MATH=ON -DENABLE_FAST_MATH=ON \
        -DCUDA_ARCH_BIN="${arch_bin}" -DCUDA_ARCH_PTX= \
        -DWITH_CUDNN=OFF -DOPENCV_DNN_CUDA=OFF \
        -DWITH_TBB=ON -DWITH_OPENMP=ON -DWITH_QT=ON \
        -DOPENCV_ENABLE_NONFREE=ON \
        -DBUILD_opencv_python3=OFF -DBUILD_opencv_python_bindings_generator=OFF \
        -DBUILD_TESTS=OFF -DBUILD_PERF_TESTS=OFF -DBUILD_EXAMPLES=OFF && \
    cmake --build /tmp/opencv/build -j"$(nproc)" --target install && \
    ldconfig && \
    rm -rf /tmp/opencv /tmp/opencv_contrib

# Environment for opencv-cuda / GTSAM / CUDA (ENV so both the later RTAB-Map build and runtime pick it up)
ENV LD_LIBRARY_PATH=/usr/local/cuda/lib64:/opt/opencv-cuda/lib:/usr/local/lib:${LD_LIBRARY_PATH}
ENV CMAKE_PREFIX_PATH=/usr/local/lib/cmake/GTSAM:/opt/opencv-cuda/lib/cmake/opencv4:${CMAKE_PREFIX_PATH}

# 2. Build GTSAM (4.3a0; remove the apt gtsam first to avoid conflicts)
RUN apt-get remove -y ros-humble-gtsam || true
RUN git clone https://github.com/borglab/gtsam.git /tmp/gtsam && \
    cd /tmp/gtsam && git checkout 4.3a0 && \
    cmake -S /tmp/gtsam -B /tmp/gtsam/build \
        -DGTSAM_BUILD_WITH_MARCH_NATIVE=OFF \
        -DGTSAM_USE_SYSTEM_EIGEN=ON \
        -DGTSAM_ENABLE_CONSISTENCY_CHECKS=OFF \
        -DGTSAM_WITH_CEPHES=ON && \
    cmake --build /tmp/gtsam/build -j"$(nproc)" --target install && \
    ldconfig && rm -rf /tmp/gtsam

# Build deps for rtabmap core's optional features (must be installed BEFORE the core build so the core links the matching symbols):
#   - liboctomap-dev: OctoMap (otherwise the host-built rtabmap_util_plugins can't find rtabmap::OctoMap)
#   - ros-humble-libpointmatcher: libpointmatcher ICP for Icp/Strategy=1 (otherwise it falls back to Strategy 0)
RUN apt-get update && apt-get install -y --no-install-recommends \
        liboctomap-dev \
        ros-humble-libpointmatcher && \
    rm -rf /var/lib/apt/lists/*

# 3. Build RTAB-Map Core (0.22.1, WITH_CUDA + opencv-cuda)
# PCL_DIR uses the arch multiarch tuple (amd64=x86_64-linux-gnu / arm64=aarch64-linux-gnu).
RUN tuple="$(dpkg-architecture -qDEB_HOST_MULTIARCH 2>/dev/null || gcc -dumpmachine)" && \
    git clone --depth 1 --branch 0.22.1 https://github.com/introlab/rtabmap.git /tmp/rtabmap && \
    source /opt/ros/humble/setup.bash && \
    cmake -S /tmp/rtabmap -B /tmp/rtabmap/build \
        -DCMAKE_CXX_STANDARD=17 \
        -DWITH_PCL=ON -DPCL_DIR=/usr/lib/${tuple}/cmake/pcl \
        -DWITH_CUDA=ON -DWITH_OPENMP=ON -DWITH_QT=ON -DWITH_OPENGV=ON \
        -DWITH_FREENECT=OFF -DWITH_REALSENSE=OFF \
        -DWITH_REALSENSE_SLAM=OFF -DWITH_REALSENSE2=OFF && \
    cmake --build /tmp/rtabmap/build -j"$(nproc)" --target install && \
    ldconfig && rm -rf /tmp/rtabmap

# 4) Runtime deps needed when running the full pipeline against the mounted host install
# (apt-layer packages that rtabmap_ros / robot_localization / amr_tools link against;
#  placed after the expensive builds so adding/removing them later doesn't bust the OpenCV/GTSAM/core cache).
RUN apt-get update && apt-get install -y --no-install-recommends \
        libgeographic-dev \
        ros-humble-geographic-msgs \
        ros-humble-apriltag-msgs \
        ros-humble-stereo-msgs \
        ros-humble-nav2-msgs \
        ros-humble-octomap ros-humble-octomap-msgs \
        ros-humble-aruco-msgs ros-humble-aruco-opencv-msgs \
        ros-humble-rmw-cyclonedds-cpp && \
    rm -rf /var/lib/apt/lists/*

# 5) find_package deps for AMRapp (the Qt app at /home/<user>/AMRapp, built in the container after mounting).
#    The rest of its CMakeLists.txt deps are already covered: Qt5/std_srvs/nav2_msgs/rviz_* by the layers above,
#    rclcpp*/sensor_msgs/nav_msgs/geometry_msgs/tf2*/lifecycle_msgs/diagnostic_msgs by ros-base,
#    define_msg/rtabmap_msgs/amr_api_actions/amr_tools/lips_nav2_msgs are workspace overlays.
#    Only action_tutorials_interfaces is a desktop/demo package that ros-base doesn't include.
RUN apt-get update && apt-get install -y --no-install-recommends \
        ros-humble-action-tutorials-interfaces && \
    rm -rf /var/lib/apt/lists/*


# DDS: bake into the image so every process (incl. shells entered via docker exec) carries the same
# settings, avoiding "some shells don't inherit it -> discovery can't see each other". compose's environment can still override.
ENV RMW_IMPLEMENTATION=rmw_cyclonedds_cpp
ENV CYCLONEDDS_URI=file:///opt/ros/lips_amr_ws/docker/cyclonedds.xml

# Interactive shells auto-source too, and write the ENV VARs exported during the build into .bashrc
RUN { \
        echo 'source /opt/ros/humble/setup.bash'; \
        echo "source ${WS}/install/setup.bash"; \
        echo 'export PATH=/usr/local/cuda/bin:$PATH'; \
        echo 'export LD_LIBRARY_PATH=/usr/local/cuda/lib64:/opt/opencv-cuda/lib:/usr/local/lib:$LD_LIBRARY_PATH'; \
        echo 'export CMAKE_PREFIX_PATH=/usr/local/lib/cmake/GTSAM:/opt/opencv-cuda/lib/cmake/opencv4:$CMAKE_PREFIX_PATH'; \
    } >> /root/.bashrc

# entrypoint: source ROS + the workspace overlay before running the command
# (commands from docker run/compose run don't go through .bashrc, so the entrypoint must do it)
COPY docker/ros_entrypoint.sh /ros_entrypoint.sh
RUN chmod +x /ros_entrypoint.sh

WORKDIR ${WS}
ENTRYPOINT ["/ros_entrypoint.sh"]
CMD ["bash"]
