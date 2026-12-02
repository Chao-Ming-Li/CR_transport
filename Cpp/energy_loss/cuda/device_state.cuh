#pragma once
// Device densities for all species in one contiguous array,
// [species][rigidity][R + 2*NG][z + 2*NG], z fastest. Each species block has
// exactly the Field3D layout (ghosts included), so a host<->device copy is
// one cudaMemcpy per species with no repacking.

#include "cuda_check.cuh"

#include "../field.hpp"

#include <stdexcept>
#include <vector>

namespace cr_cuda {

    // Kernel-side view: q[s*species_stride + k*plane + (i+NG)*row + (j+NG)].
    struct StateView {
        double *q;
        int species, nrigidity, nR, nz;
        int row;                   // nz + 2*NG
        std::size_t plane;         // (nR + 2*NG) * row
        std::size_t species_stride; // nrigidity * plane
    };

    class DeviceState {
    public:
        static constexpr int NG = Field3D::NG;

        DeviceState(int species, const Field3D &shape)
            : species_(species), nrigidity_(shape.nrigidity()), nR_(shape.nR()), nz_(shape.nz()),
              plane_(shape.spatial_size()), species_stride_(shape.data().size()) {
            if (species <= 0) throw std::invalid_argument("DeviceState needs at least one species");
            if (plane_ != static_cast<std::size_t>(nR_ + 2 * NG) * (nz_ + 2 * NG) ||
                species_stride_ != static_cast<std::size_t>(nrigidity_) * plane_)
                throw std::logic_error("Field3D layout differs from the device layout");
            buffer_.allocate(static_cast<std::size_t>(species_) * species_stride_);
            buffer_.fill_zero();
        }

        void upload(int s, const Field3D &q) {
            check(s, q);
            buffer_.upload(q.data().data(), species_stride_, static_cast<std::size_t>(s) * species_stride_);
        }
        void download(int s, Field3D &q) const {
            check(s, q);
            buffer_.download(q.data().data(), species_stride_, static_cast<std::size_t>(s) * species_stride_);
        }
        void upload(const std::vector<Field3D> &q) {
            check_count(q.size());
            for (int s = 0; s < species_; ++s) upload(s, q[s]);
        }
        void download(std::vector<Field3D> &q) const {
            check_count(q.size());
            for (int s = 0; s < species_; ++s) download(s, q[s]);
        }

        StateView view() {
            return {buffer_.data(), species_, nrigidity_, nR_, nz_, nz_ + 2 * NG, plane_, species_stride_};
        }
        int species() const noexcept { return species_; }
        std::size_t bytes() const noexcept { return buffer_.bytes(); }

    private:
        void check(int s, const Field3D &q) const {
            if (s < 0 || s >= species_) throw std::out_of_range("DeviceState species index");
            if (q.nrigidity() != nrigidity_ || q.nR() != nR_ || q.nz() != nz_)
                throw std::invalid_argument("Field3D shape differs from DeviceState");
        }
        void check_count(std::size_t n) const {
            if (n != static_cast<std::size_t>(species_)) throw std::invalid_argument("DeviceState species count");
        }
        int species_, nrigidity_, nR_, nz_;
        std::size_t plane_, species_stride_;
        DeviceBuffer<double> buffer_;
    };

} // namespace cr_cuda
