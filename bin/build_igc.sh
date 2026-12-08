#!/bin/bash

#
# Copyright (C) 2026 Intel Corporation
#
# SPDX-License-Identifier: MIT
#

#
# Build the Intel Graphics Compiler (IGC) and its required dependencies
# (LLVM/Clang, OpenCL-Clang, SPIRV-LLVM-Translator, vc-intrinsics,
# SPIRV-Tools, SPIRV-Headers) from source, and install the result to a
# local prefix (no sudo required).
#
# This follows the "Build from sources" procedure documented at:
#   https://github.com/intel/intel-graphics-compiler/blob/master/documentation/build_ubuntu.md
#
# Unlike using prebuilt IGC .deb release packages, building from source
# guarantees the resulting libraries (libigc.so, libigdfcl.so, libiga64.so)
# are linked against the *local* libstdc++/glibc, avoiding ABI mismatches
# such as:
#   "... version `GLIBCXX_3.4.31' not found (required by libigdfcl.so.2)"
# which occur when prebuilt releases are built with a newer GCC than what
# is installed locally.
#
# The LLVM version and matching OpenCL-Clang / SPIRV-LLVM-Translator
# branches are determined automatically by reading
# external/llvm/llvm_preferred_version.cmake from the checked-out IGC
# source (see the "Revision table" in the documentation linked above).
#
# Note: this script is Ubuntu-specific.
#
# Usage:
#   ./build_igc.sh [ref] [install_prefix] [build_type]
#
# [ref] is any git tag or branch of intel-graphics-compiler, e.g.:
#   - a release tag:  v2.38.5
#   - a release branch: releases/2.38.x
# If [ref] is omitted or empty (""), the newest release tag (vX.Y.Z)
# available in the intel-graphics-compiler repository is used.
#
# Examples:
#   ./build_igc.sh
#   ./build_igc.sh "" $HOME/my_prefix Debug
#   ./build_igc.sh v2.38.5
#   ./build_igc.sh releases/2.38.x $HOME/my_prefix
#   ./build_igc.sh v2.38.5 $HOME/my_prefix Debug
#
# Environment:
#   BUILD_TMPDIR  directory in which the temporary work directory is created
#                 (default: mktemp's default, i.e. $TMPDIR or /tmp). Set it to
#                 a disk-backed directory when /tmp is a size-limited tmpfs,
#                 e.g. BUILD_TMPDIR=$HOME/tmp. The directory is created if
#                 needed. It is inherited by the scripts called from this one.
#
# Releases can be found at:
#   https://github.com/intel/intel-graphics-compiler/releases

# Exit immediately on error, treat unset variables as errors, and fail on
# any command in a pipeline that fails (not just the last one).
set -euo pipefail

# Parse arguments: all of them are optional.
# IGC_REF (tag or branch) defaults to the newest release tag (vX.Y.Z) on the
# remote.
# PREFIX is the directory IGC is installed into (no sudo needed). It must
# be readable at driver/ocloc load time (LD_LIBRARY_PATH=${PREFIX}/lib).
# Defaults to $HOME/local if not specified.
# BUILD_TYPE (CMAKE_BUILD_TYPE) defaults to Release if not specified.
IGC_REF="${1:-}"
PREFIX="${2:-$HOME/local}"
BUILD_TYPE="${3:-Release}"
REPO_URL="https://github.com/intel/intel-graphics-compiler"

if [ -z "${IGC_REF}" ]; then
    echo "=== No ref given, looking up the newest release tag in ${REPO_URL} ==="
    IGC_REF="$(git ls-remote --tags --refs "${REPO_URL}.git" 2>/dev/null \
        | sed 's#.*refs/tags/##' \
        | grep -E '^v[0-9]+\.[0-9]+\.[0-9]+$' \
        | sort -V | tail -n 1 || true)"
    if [ -z "${IGC_REF}" ]; then
        echo "ERROR: could not determine the newest release tag of ${REPO_URL}" >&2
        echo "Usage: $0 [ref] [install_prefix] [build_type]" >&2
        exit 1
    fi
fi

# Validate the build type: only Release, Debug and RelWithDebInfo are
# supported (these are CMake's own build type names).
case "${BUILD_TYPE}" in
    Release|Debug|RelWithDebInfo) ;;
    *)
        echo "ERROR: '${BUILD_TYPE}' is not a valid build type." >&2
        echo "       Expected one of: Release, Debug, RelWithDebInfo" >&2
        exit 1
        ;;
esac

# Verify the ref actually exists on the remote (as either a tag or a
# branch) before doing any work.
if ! git ls-remote "${REPO_URL}.git" "refs/tags/${IGC_REF}" "refs/heads/${IGC_REF}" 2>/dev/null | grep -q .; then
    echo "ERROR: ref '${IGC_REF}' not found in ${REPO_URL} (checked tags and branches)" >&2
    echo "       See: ${REPO_URL}/releases and ${REPO_URL}/branches" >&2
    exit 1
fi

# All intermediate build artifacts go into a temporary directory that is
# printed at the end so the user can clean it up manually if desired.
# BUILD_TMPDIR (optional) overrides the parent directory of WORKDIR.
if [ -n "${BUILD_TMPDIR:-}" ]; then
    mkdir -p "${BUILD_TMPDIR}"
    WORKDIR="$(mktemp -d -p "${BUILD_TMPDIR}")"
else
    WORKDIR="$(mktemp -d)"
fi
NPROC="$(( $(nproc) > 1 ? $(nproc) / 2 : 1 ))"

echo "=== Building IGC ref: ${IGC_REF} ==="
echo "=== Install prefix: ${PREFIX} ==="
echo "=== Build type: ${BUILD_TYPE} ==="
echo "=== Work directory: ${WORKDIR} ==="
echo ""

# On exit, clean up the temporary work directory if the build succeeded
# (BUILD_OK is set to 1 right before the script exits normally). On failure,
# keep the work directory around so the user can inspect it / retry.
BUILD_OK=0
cleanup() {
    if [ "${BUILD_OK}" = "1" ]; then
        rm -rf "${WORKDIR}"
        echo ""
        echo "=== Removed temporary work directory: ${WORKDIR} ==="
    else
        echo ""
        echo "=== Build failed. Temporary files kept in: ${WORKDIR} ==="
        echo "    Remove with: rm -rf ${WORKDIR}"
    fi
}
trap cleanup EXIT

# --------------------------------------------------------------------------
# Step 1: Clone IGC at the requested ref
# --------------------------------------------------------------------------
# Shallow clone (--depth 1) is sufficient since we only need the source at
# this exact ref, not the full git history.
echo "=== [1/5] Cloning IGC (${IGC_REF}) ==="
git clone --quiet --depth 1 -b "${IGC_REF}" "${REPO_URL}.git" "${WORKDIR}/igc"

# --------------------------------------------------------------------------
# Step 2: Determine the required LLVM version
# --------------------------------------------------------------------------
# IGC pins its default/preferred LLVM version in
# external/llvm/llvm_preferred_version.cmake (DEFAULT_IGC_LLVM_VERSION,
# e.g. "17.0.6"). The matching OpenCL-Clang and SPIRV-LLVM-Translator
# branches follow the naming scheme "ocl-open-XX0" / "llvm_release_XX0"
# where XX is the LLVM major version (see the Revision table in
# documentation/build_ubuntu.md).
echo ""
echo "=== [2/5] Determining required LLVM version ==="
LLVM_VER_FILE="${WORKDIR}/igc/external/llvm/llvm_preferred_version.cmake"
if [ ! -f "${LLVM_VER_FILE}" ]; then
    echo "ERROR: ${LLVM_VER_FILE} not found; cannot determine required LLVM version." >&2
    exit 1
fi
LLVM_VERSION=$(sed -n 's/.*set(DEFAULT_IGC_LLVM_VERSION *"\([0-9.]*\)".*/\1/p' "${LLVM_VER_FILE}")
if [ -z "${LLVM_VERSION}" ]; then
    echo "ERROR: could not parse DEFAULT_IGC_LLVM_VERSION from ${LLVM_VER_FILE}." >&2
    exit 1
fi
LLVM_MAJOR="${LLVM_VERSION%%.*}"
echo "  Required LLVM version: ${LLVM_VERSION} (major: ${LLVM_MAJOR})"

# --------------------------------------------------------------------------
# Step 3: Clone build dependencies
# --------------------------------------------------------------------------
# vc-intrinsics, SPIRV-Tools and SPIRV-Headers track "master"/"main" (not
# version specific). llvm-project is cloned at the matching llvmorg-<version>
# tag. OpenCL-Clang and SPIRV-LLVM-Translator are cloned *inside* the llvm
# tree (llvm-project/llvm/projects/...) as expected by IGC's build system, at
# their version-specific branches (ocl-open-<major>0 /
# llvm_release_<major>0).
#
# Floating deps MUST be pinned to their state as of the IGC ref's commit
# date. A shallow clone of current master breaks tagged IGC releases once
# those repos move on -- e.g. vc-intrinsics commit cddd0aa (2026-11-19)
# removed dp/line/lrp/pln/sad2 and all llvm.genx.va.* intrinsics a few hours
# after IGC v2.43.10 was tagged, which still references them in
# cisa_gen_intrinsics.json, causing GenXIntrinsicsBuildMap.inc compile
# errors ("‘genx_dp2’ is not a member of ‘llvm::GenXIntrinsic’").
echo ""
echo "=== [3/5] Cloning build dependencies (LLVM ${LLVM_VERSION}) ==="
IGC_COMMIT_DATE=$(git -C "${WORKDIR}/igc" log -1 --format=%cI)
echo "  Pinning floating deps to their state as of IGC commit date: ${IGC_COMMIT_DATE}"

# Clone a floating-branch repo and check out the newest commit at or before
# IGC_COMMIT_DATE. No --depth 1: we need history for rev-list --before.
# These three repos are small enough that a full single-branch clone is fine.
clone_floating_dep_at_igc_date() {
    local url="$1"
    local dest="$2"
    local name
    name=$(basename "${dest}")
    git clone --quiet --single-branch "${url}" "${dest}"
    local rev
    rev=$(git -C "${dest}" rev-list -n 1 --before="${IGC_COMMIT_DATE}" HEAD)
    if [ -z "${rev}" ]; then
        echo "ERROR: no commit in ${name} at or before ${IGC_COMMIT_DATE}" >&2
        return 1
    fi
    git -C "${dest}" checkout --quiet "${rev}"
    echo "  ${name}: ${rev:0:12} ($(git -C "${dest}" log -1 --format=%cs "${rev}"))"
}

FLOATING_PIDS=()
clone_floating_dep_at_igc_date https://github.com/intel/vc-intrinsics \
    "${WORKDIR}/vc-intrinsics" &
FLOATING_PIDS+=($!)
clone_floating_dep_at_igc_date https://github.com/KhronosGroup/SPIRV-Tools.git \
    "${WORKDIR}/SPIRV-Tools" &
FLOATING_PIDS+=($!)
clone_floating_dep_at_igc_date https://github.com/KhronosGroup/SPIRV-Headers.git \
    "${WORKDIR}/SPIRV-Headers" &
FLOATING_PIDS+=($!)
git clone --quiet --depth 1 -b "llvmorg-${LLVM_VERSION}" https://github.com/llvm/llvm-project "${WORKDIR}/llvm-project" &
FLOATING_PIDS+=($!)
for pid in "${FLOATING_PIDS[@]}"; do
    if ! wait "${pid}"; then
        echo "ERROR: failed to clone a build dependency" >&2
        exit 1
    fi
done

mkdir -p "${WORKDIR}/llvm-project/llvm/projects"
git clone --quiet --depth 1 -b "ocl-open-${LLVM_MAJOR}0" https://github.com/intel/opencl-clang \
    "${WORKDIR}/llvm-project/llvm/projects/opencl-clang" &
pid_ocl=$!
git clone --quiet --depth 1 -b "llvm_release_${LLVM_MAJOR}0" https://github.com/KhronosGroup/SPIRV-LLVM-Translator \
    "${WORKDIR}/llvm-project/llvm/projects/llvm-spirv" &
pid_spirv=$!
wait "${pid_ocl}" || { echo "ERROR: failed to clone opencl-clang" >&2; exit 1; }
wait "${pid_spirv}" || { echo "ERROR: failed to clone SPIRV-LLVM-Translator" >&2; exit 1; }

for d in vc-intrinsics SPIRV-Tools SPIRV-Headers llvm-project \
    llvm-project/llvm/projects/opencl-clang llvm-project/llvm/projects/llvm-spirv; do
    if [ ! -d "${WORKDIR}/${d}/.git" ]; then
        echo "ERROR: failed to clone dependency: ${d}" >&2
        exit 1
    fi
done
echo "  All dependencies cloned."

# --------------------------------------------------------------------------
# Step 4: Configure and build IGC
# --------------------------------------------------------------------------
# The workspace layout (igc, vc-intrinsics, SPIRV-Tools, SPIRV-Headers and
# llvm-project as siblings) lets IGC's cmake auto-discover the sources
# built from Step 3, and link everything statically. CMAKE_INSTALL_PREFIX
# is set to our local prefix so "make install" does not require sudo.
#
# Prefer Ninja over GNU make: IGC's BiF package step registers the same
# custom command (cmake -P BiFBuildBitcode.cmake -> BiFManager-bin) as an
# OUTPUT of several targets. Parallel GNU make can run that recipe more
# than once; concurrent BiFManager-bin processes then race on the shared
# bif/ directory and abort in MemoryBuffer::getFileOrSTDIN / ErrorOr::get
# when a peer rewrites the input .bc files. Ninja deduplicates the edge.
#
# Build in phases. IGC's BiF package custom command (cmake -P
# BiFBuildBitcode.cmake) embeds paths to clang/llvm-link/opt/llvm-as but
# does NOT list those tools in DEPENDS — only BiFManager-bin and
# IBiF_matrix_generator. A bare `ninja BiFModuleCache` can therefore run
# the package step before clang-22 exists; execute_process ignores the
# missing-tool failure, cmake -E copy_if_different then errors, and the
# script still exits 0 so Ninja marks BiF "done" without OCLBiFImpl.h.
# Separately, under a single highly-parallel build BiFManagerHandler.cpp
# can compile before OCLBiFImpl.h exists (CMake add_dependencies only
# attaches an order-only edge to the libBiFManager link step).
echo ""
echo "=== [4/5] Building IGC (this can take a while) ==="
mkdir -p "${WORKDIR}/build"
cd "${WORKDIR}/build"
CMAKE_GENERATOR_ARGS=()
if command -v ninja >/dev/null 2>&1; then
    CMAKE_GENERATOR_ARGS=(-G Ninja)
    echo "  Using Ninja generator (avoids GNU make race on BiF package step)"
else
    echo "  WARNING: ninja not found; falling back to GNU make." >&2
    echo "           Parallel builds may fail in BiFManager-bin; install ninja or use make -j1." >&2
fi
cmake "${CMAKE_GENERATOR_ARGS[@]}" \
    -DCMAKE_BUILD_TYPE="${BUILD_TYPE}" \
    -DCMAKE_INSTALL_PREFIX="${PREFIX}" \
    "${WORKDIR}/igc"
echo "  Phase 1/3: clang + llvm bitcode tools (required by BiF package)"
cmake --build . --parallel "${NPROC}" \
    --target clang --target llvm-link --target opt --target llvm-as
echo "  Phase 2/3: BiFModuleCache (generates OCLBiFImpl.h)"
cmake --build . --parallel "${NPROC}" --target BiFModuleCache
if [ ! -f "${WORKDIR}/build/IGC/${BUILD_TYPE}/bif/OCLBiFImpl.h" ] && \
   [ ! -f "${WORKDIR}/build/IGC/bif/OCLBiFImpl.h" ]; then
    # Single-config generators use IGC/<BuildType>/bif; be liberal in case
    # the layout differs slightly across IGC versions.
    OCLBIF_H="$(find "${WORKDIR}/build/IGC" -path '*/bif/OCLBiFImpl.h' 2>/dev/null | head -n1 || true)"
    if [ -z "${OCLBIF_H}" ]; then
        echo "ERROR: BiFModuleCache finished but OCLBiFImpl.h was not generated." >&2
        echo "       The BiF package step likely ran without clang/llvm-link." >&2
        exit 1
    fi
fi
echo "  Phase 3/3: remaining IGC targets"
cmake --build . --parallel "${NPROC}"

# --------------------------------------------------------------------------
# Step 5: Install IGC
# --------------------------------------------------------------------------
echo ""
echo "=== [5/5] Installing IGC to ${PREFIX} ==="
cmake --build . --parallel "${NPROC}" --target install

# --------------------------------------------------------------------------
# Summary
# --------------------------------------------------------------------------
echo ""
echo "=========================================="
echo "  IGC build complete!"
echo "=========================================="
echo ""
echo "  Ref:        ${IGC_REF}"
echo "  Build type: ${BUILD_TYPE}"
echo "  LLVM:       ${LLVM_VERSION}"
echo "  Prefix:     ${PREFIX}"
echo ""
echo "  Installed libraries:"
for lib in "${PREFIX}"/lib/libigc.so* "${PREFIX}"/lib/libigdfcl.so* "${PREFIX}"/lib/libiga64.so* "${PREFIX}"/lib/libopencl-clang*.so*; do
    if [ -e "${lib}" ] && [ ! -L "${lib}" ]; then
        echo "    ${lib}"
    fi
done
echo ""
echo "  To use: LD_LIBRARY_PATH=${PREFIX}/lib:\$LD_LIBRARY_PATH"
echo ""

# Mark the build as successful so the EXIT trap removes the temporary
# work directory instead of keeping it around for debugging.
BUILD_OK=1
