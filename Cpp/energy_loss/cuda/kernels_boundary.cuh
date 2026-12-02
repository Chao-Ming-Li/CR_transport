#pragma once
// Ghost-cell fill on the device, identical to apply_boundary_conditions in
// spatial_solver.cpp: reflecting lower faces (n(-1) = n(0), n(-2) = n(1)) and
// zero outer ghosts, z ghosts first, then R ghost rows over every column
// (ghost columns included), so corner cells match the CPU too.

#include "device_state.cuh"

namespace cr_cuda {

    // z ghosts of every physical row: thread = (s, k, i).
    void launch_vertical_ghosts(StateView state, cudaStream_t stream = nullptr);
    // R ghost rows of every column including ghost columns: thread = (s, k, column).
    // Must run after the z ghosts of rows 0 and 1 are final.
    void launch_radial_ghosts(StateView state, cudaStream_t stream = nullptr);
    // Both, in the CPU order.
    void launch_boundary_conditions(StateView state, cudaStream_t stream = nullptr);

} // namespace cr_cuda
