# LIPSedge AMR Docker image (ROS 2 Humble + CUDA + RTAB-Map)

獨立 image：ROS 2 Humble (jammy) + LIPSedge librealsense2 SDK + `realsense-ros`，
另含 CUDA-enabled OpenCV、GTSAM、RTAB-Map core，以及跑完整多相機 SLAM pipeline 所需的
runtime 依賴與 **CycloneDDS**。搭配把本機 workspace 掛進容器，即可在容器內跑
`odometry_bringup` / `multi_cam_slam` 等 launch。

**Multi-arch**：同一份 Dockerfile 支援 **amd64**（dGPU，自裝 CUDA toolkit）與
**arm64 / Jetson**（L4T base 內含 CUDA）。詳見「[arm64 / Jetson 建置](#arm64--jetson-建置)」。

## 內容物
- `Dockerfile` — 主要步驟：
  1. ROS 2 Humble base + 工具（colcon、rviz2、usbutils）
  2. 安裝 LIPSedge librealsense2 SDK（`.deb`）
  3. 覆蓋 `network.json`
  4. `colcon build` realsense-ros
  5. RTAB-Map/amr_tools 建置依賴 → CUDA toolkit → **CUDA OpenCV 4.10**(`/opt/opencv-cuda`) → GTSAM → RTAB-Map core
  6. 完整 pipeline 的 runtime 依賴（geographic/apriltag/nav2/octomap/aruco msgs、GeographicLib、`rmw_cyclonedds`）
  7. 複製 camera-only launch + amr_tools config；烤入 DDS 環境變數
- `docker-compose.yml` — build + 常駐啟動，含 host network / ipc / GPU / X11 / DDS / 裝置 IP，並把本機 ws 掛進容器
- `build.sh` — 建置 wrapper：arm64/Jetson 自動偵測 JetPack(6.1/6.2) 選 base image；amd64 走預設
- `cyclonedds.xml` — CycloneDDS 設定（預設 RMW）
- `fastdds_shm.xml` — 舊的 FastDDS SHM profile（已不用，保留備查）
- `network.json` — 覆蓋 deb 預設值（IP 預設 192.168.0.100，執行期可被 `AE4_DEVICE_IP` 覆蓋）
- `librealsense2z-lipsedge-amd64.deb` / `librealsense2z-lipsedge-arm64.deb` — SDK 安裝檔，
  依容器架構選用（build 時用 `dpkg --print-architecture` 選對應檔）。arm64 deb 需自行放入。

## build context
compose 的 `context` 指向 workspace 根目錄 `/opt/ros/lips_amr_ws`，Dockerfile 才能
`COPY src/realsense-ros`、`camera_only_bringup.launch.py`、`src/amr_tools/config`。
根目錄的 `.dockerignore` 會排除 build/install/log。

## 使用（容器生命週期）
```bash
xhost +local:root                 # 允許容器顯示 GUI（見 GUI/X11 段）

cd /opt/ros/lips_amr_ws/docker/realsense
docker compose build              # build image
docker compose up -d              # 常駐啟動（restart: unless-stopped，開機/daemon 重啟自動拉起）
docker exec -it realsense_ros bash   # 進入容器（已自動 source ROS + workspace + DDS/CUDA 環境）
docker compose logs -f            # 看 log
docker compose stop / start       # 停/啟，容器保留在本機
docker compose down               # 徹底移除容器
```

> 改了 compose 的 `environment`/`ipc`/`volumes` 等設定後，必須 `docker compose up -d`
> **重建**容器才會生效（`docker exec` 進來的 shell 才會繼承新環境）。

## 完整 SLAM pipeline（掛載 host ws）
compose 已把本機 `/opt/ros/lips_amr_ws` 掛到容器相同路徑，所以容器直接用**本機編好的
install/**（realsense-ros、rtabmap_ros、amr_tools…）跑：

```bash
ros2 launch /opt/ros/lips_amr_ws/install/amr_tools/share/amr_tools/launch/odometry_bringup.launch.py
ros2 launch /opt/ros/lips_amr_ws/install/amr_tools/share/amr_tools/launch/multi_cam_slam.launch.py
```

> 本機 install 是針對 host 的完整環境編的，所以容器需要相同的 apt 層依賴（`geographic_msgs`、
> `apriltag_msgs`、`nav2_msgs`、`octomap`、`aruco_*`、GeographicLib…）。這些已寫進 Dockerfile；
> 若日後本機又新增依賴，容器缺庫時可在容器內 `rosdep install --from-paths /opt/ros/lips_amr_ws/src
> --ignore-src -y --skip-keys "librealsense2 librealsense2-gl"` 一次補齊，並回填 Dockerfile。
>
> rtabmap core 的選用功能（OctoMap、libpointmatcher）必須在 **core build 前**就裝好對應 dev 套件，
> 否則 host 編的 rtabmap_ros plugin 會出現 `undefined symbol`（已在 Dockerfile 處理）。

## DDS：CycloneDDS（取代 FastDDS）

本 image 預設 RMW 為 **CycloneDDS**（`RMW_IMPLEMENTATION=rmw_cyclonedds_cpp`），
原因是 FastDDS 在此容器內跨行程傳大影像（~900KB@30Hz）即使調 SHM/profile 仍嚴重掉 frame，
CycloneDDS 開箱即穩。設定已**烤進 Dockerfile ENV 並由 compose 帶**，所有行程（含 `docker exec`
shell、launch 起的節點）一律繼承同一份，避免「某些 shell 沒繼承 → discovery 互看不到」。

相關設定：
- compose / Dockerfile：`RMW_IMPLEMENTATION=rmw_cyclonedds_cpp`、
  `CYCLONEDDS_URI=file:///opt/ros/lips_amr_ws/docker/realsense/cyclonedds.xml`
- `cyclonedds.xml`：自動選 multicast-capable 介面、放大 socket buffer
- compose：`ipc: host`（共用 host 的 `/dev/shm`）、`network_mode: host`
- host sysctl（一次性，`network_mode: host` 下容器沿用）：
  ```bash
  sudo sysctl -w net.core.rmem_max=2147483647
  echo 'net.core.rmem_max=2147483647' | sudo tee /etc/sysctl.d/10-ros2-dds.conf
  sudo sysctl -p /etc/sysctl.d/10-ros2-dds.conf
  ```

驗證跨行程影像頻率：
```bash
ros2 topic hz /camera0/color/image_raw   # 應接近發佈端 ~30Hz
```

### 雷區 1：CycloneDDS 不要鎖在 `lo`
`cyclonedds.xml` **不要**把介面限定成 `lo`——loopback 不支援 multicast，CycloneDDS 會關掉
multicast 改 unicast，節點一多就 `Failed to find a free participant index for domain 0`、
節點建不起來。讓它自動選（或指定 `enp45s0`/`wlp46s0` 等實體介面，**別選 lo**）。

### 雷區 2：CycloneDDS 嚴格執行 QoS 相容性
FastDDS 常默默放行不相容 QoS，CycloneDDS 會直接拒絕配對：**`RELIABLE` 訂閱端無法配
`BEST_EFFORT` 發佈端**（best_effort reader 才能同時配 best_effort/reliable writer）。

診斷：
```bash
ros2 topic info <topic> --verbose   # 比對 publisher 與各 subscriber 的 Reliability
```
找「RELIABLE 訂閱端 ↔ BEST_EFFORT 發佈端」的組合，把該訂閱端改 best_effort。

已修案例：`multi_cam_slam` 的 `rtabmap_viz` 對 `/camera0/odom_recovered`（發佈端 BEST_EFFORT）
原本以 RELIABLE 訂閱 → CycloneDDS 擋掉 → approx_sync 湊不齊、整個顯示沒資料。
解法是 rtabmap_viz 參數加 `qos_odom: 2`（BEST_EFFORT）。

### 雷區 3：launch 內勿強制 RMW
`multi_cam_slam.launch.py` 原本用 `SetEnvironmentVariable` 強制 `rmw_fastrtps_cpp`，會覆蓋容器的
CycloneDDS。已移除；若 `colcon build` 後又跑回 FastDDS，檢查此處。

## GUI / X11（rviz2、rtabmap_viz、realsense-viewer）

容器顯示 GUI 需連本機 X server。compose 已掛 `/tmp/.X11-unix` 並用 host 網路，但容器內 root 仍需
**X 授權**，否則會看到 `Authorization required ... could not connect to display :1`。

兩種解法擇一：
1. 每次啟動前在本機授權本地 root（X server 重啟/重開機後需重做）：
   ```bash
   xhost +local:root
   ```
2. compose 掛載本機 XAUTHORITY（一勞永逸）：
   ```yaml
       environment:
         - DISPLAY=${DISPLAY}
         - XAUTHORITY=/tmp/.xauth
       volumes:
         - /run/user/1000/gdm/Xauthority:/tmp/.xauth:ro
   ```

> `DISPLAY` 需與本機一致（本機目前為 `:1`，X socket 為 `/tmp/.X11-unix/X1`）。
> 只想看版本不開視窗：`QT_QPA_PLATFORM=offscreen rtabmap --version`。

## GPU / CUDA（CUDA-enabled OpenCV）

image 內含原始碼編譯的 CUDA OpenCV（`/opt/opencv-cuda`，4.10.0，`CUDA_ARCH_BIN=8.9` 對應 RTX 4060；
換卡改 Dockerfile 的 `CUDA_ARCH_BIN` ARG）。compose 已設 `gpus: all`，但**host 必須先裝
`nvidia-container-toolkit`**，否則 `docker compose up` 會報
`could not select device driver "" with capabilities: [[gpu]]`。

安裝 toolkit（一次性）：
```bash
curl -fsSL https://nvidia.github.io/libnvidia-container/gpgkey | \
  sudo gpg --dearmor -o /usr/share/keyrings/nvidia-container-toolkit-keyring.gpg
curl -s -L https://nvidia.github.io/libnvidia-container/stable/deb/nvidia-container-toolkit.list | \
  sed 's#deb https://#deb [signed-by=/usr/share/keyrings/nvidia-container-toolkit-keyring.gpg] https://#g' | \
  sudo tee /etc/apt/sources.list.d/nvidia-container-toolkit.list

sudo apt-get update && sudo apt-get install -y nvidia-container-toolkit
sudo nvidia-ctk runtime configure --runtime=docker
sudo systemctl restart docker          # ← configure 後務必重啟 daemon，否則仍報上面的錯
```

驗證 GPU 能進容器：
```bash
sudo docker run --rm --gpus all nvidia/cuda:12.6.3-base-ubuntu22.04 nvidia-smi
```

> 常見坑：`nvidia-ctk: command not found` 表示第一步 `apt install` 沒成功；configure 後忘了
> `systemctl restart docker`，`gpus` 仍會找不到 driver。兩者都到位後再 `docker compose up -d`。

## arm64 / Jetson 建置

同一份 Dockerfile 依容器架構分流：

| 項目 | amd64（dGPU） | arm64 / Jetson |
|---|---|---|
| BASE_IMAGE | `ros:humble-ros-base-jammy` | 含 ROS Humble 的 **L4T base**（如 `dustynv/ros:humble-ros-base-l4t-r36.2.0`） |
| CUDA | 本檔自裝 `cuda-toolkit-12-6` | 由 L4T base 內含，**跳過安裝** |
| SDK deb | `librealsense2z-lipsedge-amd64.deb` | `librealsense2z-lipsedge-arm64.deb` |
| CUDA_ARCH_BIN | 8.9（RTX 4060） | 8.7（Orin）/ 7.2（Xavier） |
| PCL_DIR | `x86_64-linux-gnu` | `aarch64-linux-gnu`（自動） |

**在 Jetson 上建置**（於 Jetson 原生建，架構即 arm64）—— 用 `build.sh` 自動依 JetPack 切 base image：
```bash
# 1) 放入 arm64 SDK deb
cp <arm64 sdk>.deb docker/realsense/librealsense2z-lipsedge-arm64.deb

# 2) build.sh 偵測 JetPack(6.1/6.2) → 自動設 BASE_IMAGE + CUDA_ARCH_BIN=8.7，再 docker compose build
cd /opt/ros/lips_amr_ws/docker/realsense
./build.sh
docker compose up -d
```

`build.sh` 的 JetPack→base image 對應（**請確認 tag 與你 Jetson 可 pull 的一致，不符用 env 覆蓋**）：

| JetPack | L4T | 預設 BASE_IMAGE（可用 `JP61_BASE` / `JP62_BASE` env 覆蓋） |
|---|---|---|
| 6.1 | r36.4.0 | `dustynv/ros:humble-ros-base-r36.4.0` |
| 6.2 | r36.4.3 | `dustynv/ros:humble-ros-base-r36.4.3` |

偵測方式：先讀 `nvidia-jetpack` 套件版本，取不到則用 `nvidia-l4t-core` 的 L4T 版本對應。覆蓋範例：
```bash
JP62_BASE=my/ros-l4t:custom ./build.sh           # 換 base image
CUDA_ARCH_BIN=7.2 ./build.sh                      # 例如 Xavier
```

> base image 必須**同時**含 ROS 2 Humble 與 CUDA（JetPack 6 / L4T r36 = Ubuntu 22.04，對應 Humble）。
> amd64 上跑 `./build.sh` 會自動略過偵測、走 Dockerfile 預設（等同 `docker compose build`）。
> Jetson 的 GPU 執行期一樣靠 `nvidia-container-toolkit`（JetPack 6 內含），compose 的 `gpus: all` 可用；
> 舊版若不吃 `gpus`，改用 `runtime: nvidia`。

## 更新 .deb 版本
複製新版 deb 成對應架構的檔名覆蓋即可：
```bash
# amd64
cp ~/Downloads/librealsense2z-lipsedge_..._amd64.deb \
   docker/realsense/librealsense2z-lipsedge-amd64.deb
# arm64（Jetson）
cp <arm64 sdk>.deb docker/realsense/librealsense2z-lipsedge-arm64.deb

docker compose build --no-cache
```

## 注意
- `.deb` 為 **focal(20.04)** 版，image 以 **jammy(22.04)** 為底；本機既有環境驗證可運作，SDK 改版需重新確認相依性。
- `realsense2_camera` 透過 `find_package(realsense2)` 抓 `/usr/local/lib/cmake/realsense2z/`，Dockerfile 已設 `CMAKE_PREFIX_PATH=/usr/local`。
- 改 Dockerfile 的早期層（如 base 依賴）會讓 OpenCV/GTSAM/core 的快取失效、重 build 很久；
  純 runtime 依賴已放在 core build **之後**，增刪不影響昂貴層的快取。

```
# Install prerequisites
sudo apt-get update
sudo apt-get install -y ca-certificates curl gnupg lsb-release

# Add Docker's official GPG key
sudo mkdir -p /etc/apt/keyrings
curl -fsSL https://download.docker.com/linux/ubuntu/gpg | sudo gpg --dearmor -o /etc/apt/keyrings/docker.gpg

# Set up the stable repository for Jetson (ARM64)
echo \
  "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.gpg] https://download.docker.com/linux/ubuntu \
  $(lsb_release -cs) stable" | sudo tee /etc/apt/sources.list.d/docker.list > /dev/null

# Update package database
sudo apt-get update

```

```
sudo apt-get install -y \
  docker-ce=5:27.5.1-1~ubuntu.22.04~jammy \
  docker-ce-cli=5:27.5.1-1~ubuntu.22.04~jammy \
  docker-compose-plugin

sudo apt-mark hold docker-ce docker-ce-cli

```

```
# 1. Add NVIDIA container-toolkit apt repo
curl -fsSL https://nvidia.github.io/libnvidia-container/gpgkey | \
  sudo gpg --dearmor -o /usr/share/keyrings/nvidia-container-toolkit-keyring.gpg
curl -s -L https://nvidia.github.io/libnvidia-container/stable/deb/nvidia-container-toolkit.list | \
  sed 's#deb https://#deb [signed-by=/usr/share/keyrings/nvidia-container-toolkit-keyring.gpg] https://#g' | \
  sudo tee /etc/apt/sources.list.d/nvidia-container-toolkit.list

# 2. Install it
sudo apt-get update
sudo apt-get install -y nvidia-container-toolkit

# 3. Register the nvidia runtime with Docker (merges into daemon.json, keeps our network opt)
sudo nvidia-ctk runtime configure --runtime=docker --set-as-default

# 4. Restart Docker
sudo systemctl restart docker

# 5. Verify the runtime is registered
docker info | grep -i -A2 'Runtimes'

```