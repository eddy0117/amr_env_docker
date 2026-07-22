# syntax=docker/dockerfile:1
# LIPSedge AMR image (ROS 2 Humble) — multi-arch: amd64 + arm64/Jetson
#
ARG BASE_IMAGE=dustynv/ros:humble-desktop-l4t-r36.4.0
FROM ${BASE_IMAGE}

# buildx 會自動帶入 TARGETARCH（amd64 / arm64）；RUN 內另以 dpkg --print-architecture 為準。
ARG TARGETARCH

ENV DEBIAN_FRONTEND=noninteractive
SHELL ["/bin/bash", "-lc"]

ARG WS=/opt/ros/lips_amr_ws

# 0) 更新已過期的 ROS 2 apt 簽章金鑰（OSRF 已續期同一把 key F42ED6FBAB17C654）。
#    base image 內烤進的舊金鑰已過期 → apt-get update 對 packages.ros.org 報
#    「EXPKEYSIG / not signed」。apt 可直接讀 ASCII-armored keyring，故用 wget
#    把續期後的 ros.key 覆蓋掉 base image 的 signed-by keyring（偵測不到則用標準路徑）。
RUN set -eu; \
    keyring="$(grep -rhoE 'signed-by=[^] ]+' /etc/apt/sources.list /etc/apt/sources.list.d/ 2>/dev/null | head -n1 | cut -d= -f2)"; \
    keyring="${keyring:-/usr/share/keyrings/ros-archive-keyring.gpg}"; \
    wget -qO "$keyring" https://raw.githubusercontent.com/ros/rosdistro/master/ros.key; \
    echo "[ros-key] refreshed keyring at: $keyring"

# 1) ROS 2 Humble 已內含於 base image，補上 colcon 等工具
RUN apt-get update && apt-get install -y --no-install-recommends \
        python3-colcon-common-extensions \
        usbutils \
        ros-humble-rviz2 \
        ros-humble-ros2cli \
        ros-humble-ros2run \
        ros-humble-ros2topic \
        ros-humble-ros2launch \
        ros-humble-ros2node \
        ros-humble-std-srvs && \
    rm -rf /var/lib/apt/lists/*


# 2) 安裝 LIPSedge librealsense2 SDK（依容器架構選 deb；依賴交由 apt 解析）
# build context 需有 librealsense2z-lipsedge-amd64.deb 與/或 -arm64.deb（見 README）。
COPY docker/librealsense2z-lipsedge-*.deb /tmp/debs/
RUN arch="$(dpkg --print-architecture)" && \
    deb="/tmp/debs/librealsense2z-lipsedge-${arch}.deb" && \
    if [ ! -f "$deb" ]; then echo "[ERROR] 找不到 $arch 的 SDK deb：$deb" >&2; ls -l /tmp/debs >&2; exit 1; fi && \
    apt-get update && \
    apt-get install -y --no-install-recommends "$deb" && \
    rm -rf /tmp/debs /var/lib/apt/lists/* && \
    ldconfig

# 3) network.json：用本機內容覆蓋 deb 預設值；裝置 IP 由執行期 AE4_DEVICE_IP 覆蓋
COPY docker/network.json /usr/local/bin/network.json

# 1. Install Dependencies（對應 amr_tools/README.md「1. Install Dependencies」）
# 注意：不裝 apt 的 libopencv-dev。dustynv L4T base image 已內含 CUDA-enabled
# OpenCV（以 deb 套件 opencv-dev 安裝，headers 在 /usr/include/opencv4），且本檔
# 後面又自行 build 一份到 /opt/opencv-cuda。裝 apt 版會與 base 的 opencv-dev 互搶
# /usr/include/opencv4/... 檔案而 dpkg 衝突；force-overwrite 還會用無 CUDA 的版本
# 蓋掉 base 的 CUDA 版，故直接略過。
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

# CUDA toolkit（編譯 CUDA-enabled OpenCV 需要 nvcc）
#   - amd64：從 NVIDIA ubuntu repo 裝 cuda-toolkit-12-6，並建 /usr/local/cuda symlink。
#   - arm64/Jetson：CUDA 由 L4T base 內含，跳過安裝（symlink 已存在）。
RUN if [ "$(dpkg --print-architecture)" = "amd64" ]; then \
        wget -qO /tmp/cuda-keyring.deb \
            https://developer.download.nvidia.com/compute/cuda/repos/ubuntu2204/x86_64/cuda-keyring_1.1-1_all.deb && \
        dpkg -i /tmp/cuda-keyring.deb && rm /tmp/cuda-keyring.deb && \
        apt-get update && apt-get install -y --no-install-recommends cuda-toolkit-12-6 && \
        ln -sf /usr/local/cuda-12.6 /usr/local/cuda && \
        rm -rf /var/lib/apt/lists/*; \
    else \
        echo "[arm64/Jetson] CUDA 由 L4T base 提供，跳過 cuda-toolkit 安裝"; \
        test -d /usr/local/cuda || ln -sf "$(ls -d /usr/local/cuda-* 2>/dev/null | head -1)" /usr/local/cuda; \
    fi

# 2. Build with CUDA-enabled OpenCV（opencv + opencv_contrib 4.10.0 -> /opt/opencv-cuda）
# CUDA_ARCH_BIN 留空則依架構自動：amd64=8.9（RTX 4060）、arm64=8.7（Jetson Orin）；
# 換卡/換板可用 --build-arg CUDA_ARCH_BIN=<cc> 覆蓋（Xavier=7.2）。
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

# opencv-cuda / GTSAM / CUDA 的環境變數（ENV 讓後續 RTAB-Map build 與執行期都吃得到）
ENV LD_LIBRARY_PATH=/usr/local/cuda/lib64:/opt/opencv-cuda/lib:/usr/local/lib:${LD_LIBRARY_PATH}
ENV CMAKE_PREFIX_PATH=/usr/local/lib/cmake/GTSAM:/opt/opencv-cuda/lib/cmake/opencv4:${CMAKE_PREFIX_PATH}

# 2. Build GTSAM（4.3a0；先移除 apt 版 gtsam 避免衝突）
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

# rtabmap core 的選用功能 build 依賴（須在 core build 之前，core 才會帶對應符號）：
#   - liboctomap-dev：OctoMap（否則 host 編的 rtabmap_util_plugins 找不到 rtabmap::OctoMap）
#   - ros-humble-libpointmatcher：Icp/Strategy=1 的 libpointmatcher ICP（否則退回 Strategy 0）
RUN apt-get update && apt-get install -y --no-install-recommends \
        liboctomap-dev \
        ros-humble-libpointmatcher && \
    rm -rf /var/lib/apt/lists/*

# 3. Build RTAB-Map Core（0.22.1，WITH_CUDA + opencv-cuda）
# PCL_DIR 依架構的 multiarch tuple（amd64=x86_64-linux-gnu / arm64=aarch64-linux-gnu）。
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

# 4) 掛載 host install 跑完整 pipeline 時所需的 runtime 依賴
# （rtabmap_ros / robot_localization / amr_tools 連結到的 apt 層套件；
#   放在昂貴 build 之後，日後增刪不影響 OpenCV/GTSAM/core 快取。）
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

# 5) AMRapp（/home/<user>/AMRapp 的 Qt 應用，掛載後於容器內 build）的 find_package 依賴。
#    CMakeLists.txt 其餘依賴已被涵蓋：Qt5/std_srvs/nav2_msgs/rviz_* 由上面各層裝、
#    rclcpp*/sensor_msgs/nav_msgs/geometry_msgs/tf2*/lifecycle_msgs/diagnostic_msgs 由
#    ros-base 內含、define_msg/rtabmap_msgs/amr_api_actions/amr_tools/lips_nav2_msgs 為
#    workspace overlay。唯 action_tutorials_interfaces 屬 desktop/demo 套件，ros-base 不含。
RUN apt-get update && apt-get install -y --no-install-recommends \
        ros-humble-action-tutorials-interfaces && \
    rm -rf /var/lib/apt/lists/*


# DDS：烤進 image，讓所有行程（含 docker exec 進來的 shell）一律自帶相同設定，
# 避免「某些 shell 沒繼承 → discovery 互看不到」。compose 的 environment 仍可覆蓋。
ENV RMW_IMPLEMENTATION=rmw_cyclonedds_cpp
ENV CYCLONEDDS_URI=file:///opt/ros/lips_amr_ws/docker/cyclonedds.xml

# 互動式 shell 也自動 source，並把建置過程 export 的 ENV VAR 寫進 .bashrc
RUN { \
        echo 'source /opt/ros/humble/setup.bash'; \
        echo "source ${WS}/install/setup.bash"; \
        echo 'export PATH=/usr/local/cuda/bin:$PATH'; \
        echo 'export LD_LIBRARY_PATH=/usr/local/cuda/lib64:/opt/opencv-cuda/lib:/usr/local/lib:$LD_LIBRARY_PATH'; \
        echo 'export CMAKE_PREFIX_PATH=/usr/local/lib/cmake/GTSAM:/opt/opencv-cuda/lib/cmake/opencv4:$CMAKE_PREFIX_PATH'; \
    } >> /root/.bashrc

# entrypoint：source ROS + workspace overlay 後再執行指令
# （docker run/compose run 的指令不會經過 .bashrc，必須靠 entrypoint）
COPY docker/ros_entrypoint.sh /ros_entrypoint.sh
RUN chmod +x /ros_entrypoint.sh

WORKDIR ${WS}
ENTRYPOINT ["/ros_entrypoint.sh"]
CMD ["bash"]
