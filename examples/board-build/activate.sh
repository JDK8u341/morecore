# SPDX-License-Identifier: Apache-2.0
# Source this file in a PL login shell. The compiler stays on the persistent disk.
if [ -x /persist/morecore-native-cxx-14.3.0-pgo/bin/gcc ]; then
    export MC_KIT=/persist/morecore-native-cxx-14.3.0-pgo
    case ":${PATH:-}:" in
        *:"$MC_KIT/bin":*) ;;
        *) export PATH="$MC_KIT/bin:${PATH:-/bin:/sbin:/usr/bin}" ;;
    esac
fi
