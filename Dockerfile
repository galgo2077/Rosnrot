##############################################################################
# LAYER 1 — OS (shared foundation, everything below builds from this in
# independent parallel branches so editing one layer never rebuilds another)
##############################################################################
FROM rockylinux:9 AS layer1-os

ARG USERNAME=galgo
ARG USER_UID=1000
ARG USER_GID=1000

RUN groupadd -g "${USER_GID}" "${USERNAME}" \
    && useradd -u "${USER_UID}" -g "${USER_GID}" -m -s /usr/bin/zsh "${USERNAME}" || true

##############################################################################
# LAYER 3 — CUDA toolkit (13.3, matching host toolkit) — independent branch,
# self-contained entirely under /usr/local/cuda-13.3
##############################################################################
FROM layer1-os AS layer3-cuda

# NOTE: driver must be >= ~580 for CUDA 13.x. Installed per explicit request.
RUN dnf install -y --allowerasing curl \
    && curl -fsSL -o /etc/yum.repos.d/cuda-rhel9.repo https://developer.download.nvidia.com/compute/cuda/repos/rhel9/x86_64/cuda-rhel9.repo \
    && dnf install -y cuda-toolkit-13-3 \
    && dnf clean all

##############################################################################
# LAYER 4 — programming languages (Python 3.11-3.14 via pyenv, Rust via
# rustup) — independent branch, self-contained under $HOME
##############################################################################
FROM layer1-os AS layer4-langs

ARG USERNAME=galgo

RUN dnf install -y --allowerasing \
        gcc gcc-c++ make patch git curl \
        zlib-devel bzip2 bzip2-devel readline-devel sqlite sqlite-devel \
        openssl-devel tk-devel libffi-devel xz-devel \
    && dnf clean all

USER ${USERNAME}
WORKDIR /home/${USERNAME}

RUN git clone --depth=1 https://github.com/pyenv/pyenv.git .pyenv
ENV PYENV_ROOT="/home/${USERNAME}/.pyenv"
ENV PATH="${PYENV_ROOT}/bin:${PYENV_ROOT}/shims:${PATH}"

RUN pyenv install 3.11.13 \
    && pyenv install 3.12.11 \
    && pyenv install 3.13.9 \
    && pyenv install 3.14.6 \
    && pyenv global 3.14.6 3.13.9 3.12.11 3.11.13

RUN curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs | sh -s -- -y

##############################################################################
# LAYER 2 — apps & services (zsh env, tmux, btop, fastfetch, nano, Claude
# Code, SSH). Changes here never invalidate layer3/layer4 above.
##############################################################################
FROM layer1-os AS layer2-apps

ARG USERNAME=galgo
ARG USER_UID=1000
ARG USER_GID=1000

RUN dnf install -y epel-release \
    && dnf install -y --allowerasing \
        zsh \
        git \
        curl \
        sudo \
        which \
        tmux \
        btop \
        fastfetch \
        nano \
        openssh-clients \
    && dnf clean all

RUN echo "${USERNAME} ALL=(ALL) NOPASSWD:ALL" > /etc/sudoers.d/${USERNAME}

USER ${USERNAME}
WORKDIR /home/${USERNAME}

# oh-my-zsh + the plugins/theme referenced by the copied .zshrc
RUN git clone --depth=1 https://github.com/ohmyzsh/ohmyzsh.git .oh-my-zsh \
    && git clone --depth=1 https://github.com/zsh-users/zsh-autosuggestions .oh-my-zsh/custom/plugins/zsh-autosuggestions \
    && git clone --depth=1 https://github.com/zsh-users/zsh-syntax-highlighting .oh-my-zsh/custom/plugins/zsh-syntax-highlighting \
    && git clone --depth=1 https://github.com/romkatv/powerlevel10k.git .oh-my-zsh/custom/themes/powerlevel10k

# your actual host dotfiles
COPY --chown=${USER_UID}:${USER_GID} dotfiles/.zshrc .zshrc
RUN sed -i 's/^plugins=(git zsh-autosuggestions zsh-syntax-highlighting)$/plugins=(git zsh-autosuggestions zsh-syntax-highlighting ssh ssh-agent)/' .zshrc
COPY --chown=${USER_UID}:${USER_GID} dotfiles/.zshenv .zshenv
COPY --chown=${USER_UID}:${USER_GID} dotfiles/.zshrc.pre-oh-my-zsh .zshrc.pre-oh-my-zsh
COPY --chown=${USER_UID}:${USER_GID} dotfiles/.shell.pre-oh-my-zsh .shell.pre-oh-my-zsh
COPY --chown=${USER_UID}:${USER_GID} dotfiles/.p10k.zsh .p10k.zsh

# tmux: mouse mode on, autostart from zsh (skipped inside an existing tmux/screen session)
COPY --chown=${USER_UID}:${USER_GID} dotfiles/.tmux.conf .tmux.conf

# startup banner: ASCII "rosenrot" + a trimmed fastfetch (distro/kernel/cpu/gpu/ram/disk only)
COPY --chown=${USER_UID}:${USER_GID} dotfiles/banner.txt .rosenrot-banner.txt
RUN printf '\n# rosenrot startup banner (once per container start, not per tmux pane)\nif [[ -z "$TMUX" && -z "$STY" && -z "$ROSENROT_BANNER_SHOWN" && $- == *i* ]]; then\n    export ROSENROT_BANNER_SHOWN=1\n    cat ~/.rosenrot-banner.txt\n    fastfetch --structure "OS:Kernel:CPU:GPU:Memory:Disk" --logo none\nfi\n\n# Auto-start tmux with mouse mode enabled\nif [[ -z "$TMUX" && -z "$STY" && $- == *i* ]]; then\n    exec tmux new-session -A -s main\nfi\n' >> .zshrc

# Claude Code CLI — fresh install (no credentials baked into the image, log in at runtime)
RUN curl -fsSL https://claude.ai/install.sh | bash

USER root

##############################################################################
# MERGE — combine layer2 (apps/dotfiles), layer3 (CUDA), layer4 (languages)
# into the final image. This is where the "6 layers" the user reasons about
# come together; only this stage's own instructions ever need to rerun when
# apps/dotfiles change.
##############################################################################
FROM layer2-apps AS layer-merge

ARG USERNAME=galgo
ARG USER_UID=1000
ARG USER_GID=1000

# --- CUDA ---
COPY --from=layer3-cuda /usr/local/cuda-13.3 /usr/local/cuda-13.3
RUN ln -s /usr/local/cuda-13.3 /usr/local/cuda \
    && printf '/usr/local/cuda/targets/x86_64-linux/lib\n' > /etc/ld.so.conf.d/000_cuda.conf \
    && ldconfig
ENV PATH="/usr/local/cuda/bin:${PATH}"
ENV LD_LIBRARY_PATH="/usr/local/cuda/lib64:${LD_LIBRARY_PATH}"

# --- Python (pyenv) + Rust (cargo/rustup) ---
COPY --from=layer4-langs --chown=${USER_UID}:${USER_GID} /home/${USERNAME}/.pyenv /home/${USERNAME}/.pyenv
COPY --from=layer4-langs --chown=${USER_UID}:${USER_GID} /home/${USERNAME}/.cargo /home/${USERNAME}/.cargo
COPY --from=layer4-langs --chown=${USER_UID}:${USER_GID} /home/${USERNAME}/.rustup /home/${USERNAME}/.rustup
ENV PYENV_ROOT="/home/${USERNAME}/.pyenv"
ENV PATH="${PYENV_ROOT}/bin:${PYENV_ROOT}/shims:/home/${USERNAME}/.cargo/bin:${PATH}"

USER ${USERNAME}
WORKDIR /home/${USERNAME}
RUN printf '\n# pyenv\nexport PYENV_ROOT="$HOME/.pyenv"\nexport PATH="$PYENV_ROOT/bin:$PATH"\neval "$(pyenv init -)"\n\n# rust/cargo\n. "$HOME/.cargo/env"\n' >> .zshrc

USER root

##############################################################################
# LAYER 5 — the program (placeholder: fill in per project)
##############################################################################
FROM layer-merge AS layer5-program

ARG USERNAME=galgo
USER ${USERNAME}
WORKDIR /home/${USERNAME}/app

# COPY . .
# ENTRYPOINT ["..."]
# CMD ["..."]

##############################################################################
# LAYER 6 — dependencies (placeholder: fill in per project)
##############################################################################
FROM layer5-program AS layer6-deps

ARG USERNAME=galgo

# pip install -r requirements.txt
# cargo build --release

USER ${USERNAME}
WORKDIR /home/${USERNAME}
CMD ["/usr/bin/zsh", "-l"]
