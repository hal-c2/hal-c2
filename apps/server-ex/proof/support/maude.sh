#!/bin/sh
# The Maude of a proof (HalC2.Proof.pool_spec/1), which the kernel kills once the
# process that started it is gone. It keeps this PID.
exec setpriv --pdeathsig KILL "$HAL_C2_PROOF_MAUDE" "$@"
