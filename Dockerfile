FROM ubuntu:resolute

# Host runtime capability hint for nvidia-container-toolkit (ignored on non-NV hosts).
# Note: "compute" typically injects NVIDIA's native OpenCL ICD (nvidia.icd) alongside
# Vulkan (nvidia_icd.json). To test Vulkan-only host injection for clvk, switch to:
# ENV NVIDIA_DRIVER_CAPABILITIES=graphics,utility
ENV NVIDIA_DRIVER_CAPABILITIES=compute,utility,graphics

# Set noninteractive environment globally
ENV DEBIAN_FRONTEND=noninteractive
ENV LANG=C.UTF-8 \
    LANGUAGE=C.UTF-8 \
    LC_ALL=C.UTF-8

# Rusticl defaults for AMD (and Intel if iris is kept alongside intel-opencl-icd).
# fp64 is gated independently of fp16 in rusticl; append ",fp16" once patched Mesa is built.
ENV RUSTICL_ENABLE=radeonsi,iris
ENV RUSTICL_FEATURES=fp64
RUN { \
      echo "RUSTICL_ENABLE=radeonsi,iris,zink"; \
      echo "RUSTICL_FEATURES=fp64"; \
    } >> /etc/environment && \
    { \
      echo "export RUSTICL_ENABLE=radeonsi,iris,zink"; \
      echo "export RUSTICL_FEATURES=fp64"; \
    } > /etc/profile.d/opencl.sh && \
    chmod 644 /etc/profile.d/opencl.sh && \
    { \
      echo "export RUSTICL_ENABLE=radeonsi,iris,zink"; \
      echo "export RUSTICL_FEATURES=fp64"; \
    } >> /root/.bashrc

# Configure architecture, repositories, and upgrade base system
RUN apt-get update && \
    apt-get install -y --no-install-recommends apt-utils software-properties-common && \
    add-apt-repository -y multiverse && \
    apt-get update && \
    apt-get -y upgrade

# Install consolidated packages logically grouped
RUN apt-get install -y --no-install-recommends \
    # Base Utilities & Networking
    adduser btop curl linux-tools-generic locales lynx mc net-tools wget fastfetch \
    # X11, Desktop & VNC
    dbus-x11 novnc screen ssh-askpass-gnome tigervnc-scraping-server tightvncserver x11vnc xfce4 xfce4-goodies xrdp arc-theme xterm xvfb gnome-keyring fonts-noto-color-emoji \
    # Virtualization
    bridge-utils libvirt-clients libvirt-daemon-system open-vm-tools virt-manager \
    # Development, Libraries & Drivers
    ant clinfo vulkan-tools mesa-vulkan-drivers dkms freeglut3-dev git git-lfs unzip intel-gpu-tools intel-opencl-icd libegl1-mesa-dev libgl1-mesa-dev libgles2-mesa-dev libglvnd-dev libsdl1.2-dev lm-sensors mesa-opencl-icd mesa-utils ocl-icd-libopencl1 ocl-icd-opencl-dev opencl-headers openjdk-21-jdk pkg-config python3-pip python3-setuptools qv4l2

# Generate and select a UTF-8 locale
RUN locale-gen C.UTF-8 && update-locale LANG=C.UTF-8 LC_ALL=C.UTF-8 LANGUAGE=C.UTF-8

# hard allow for pip packages to be installed in main
RUN pip config set global.break-system-packages true

# Native HF xet support
RUN curl -sSfL https://hf.co/git-xet/install.sh | sh

# install chrome (amd64 or arm64)
RUN ARCH="$(dpkg --print-architecture)" && \
    wget -qO /tmp/chrome.deb "https://dl.google.com/linux/direct/google-chrome-stable_current_${ARCH}.deb" && \
    apt-get install -y /tmp/chrome.deb && \
    rm /tmp/chrome.deb
RUN sed -i 's|^Exec=/usr/bin/google-chrome-stable|Exec=/usr/bin/google-chrome-stable --no-sandbox --disable-gpu|' \
    /usr/share/applications/google-chrome.desktop

# Gnome-terminal invocation fix and layer cleanup
RUN apt-get remove -y gnome-terminal && \
    apt-get purge -y gnome-terminal && \
    apt-get install -y gnome-terminal && \
    apt-get -y remove xfce4-power-manager && \
    apt-get autoremove -y && \
    apt-get clean && \
    rm -rf /var/lib/apt/lists/*

# Add user and set up necessary directories/files
RUN adduser --disabled-password --gecos "" thereminq && \
    cp /usr/share/novnc/vnc.html /usr/share/novnc/index.html && \
    mkdir -p /root/.vnc /root/.config/tigervnc

# Copy desktop background
COPY thereminq-wide.png /usr/share/xfce4/backdrops/xubuntu-wallpaper.png

# copy mesa fp16 scripts
COPY build_mesa_rusticl_fp16.sh /root/build_mesa_rusticl_fp16.sh
COPY build_mesa_rusticl_fp16-all.sh /root/build_mesa_rusticl_fp16-all.sh
COPY build_clvk.sh /root/build_clvk.sh
COPY patch_mesa_clc22.sh /root/patch_mesa_clc22.sh

# build and patch abstractions - divert Lavapipe ICD so apt upgrades do not restore it
RUN chmod 755 /root/*.sh
RUN cd /root && ./patch_mesa_clc22.sh && apt-get clean
RUN cd /root && ./build_clvk.sh && apt-get clean
RUN if [ -f /usr/share/vulkan/icd.d/lvp_icd.json ]; then \
        dpkg-divert --local --rename --add /usr/share/vulkan/icd.d/lvp_icd.json; \
    fi

# upgrade mesa stack (disabled while stock Ubuntu 26.2.4 Mesa is active; enable once verified)
# RUN cd /root && ./build_mesa_rusticl_fp16.sh && apt-get clean

# Copy scripts and configurations
COPY run /root/
RUN chmod 755 /root/run

COPY xorg.conf /usr/share/X11/xorg.conf.d/
COPY passwd xstartup /root/.vnc/

# Apply execute permissions
RUN chmod 755 /root/run /root/.vnc/xstartup

EXPOSE 3389 5900 6080
ENTRYPOINT ["/root/run"]
