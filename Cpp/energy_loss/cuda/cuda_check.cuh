#pragma once
// Error checking and an RAII device array for the CUDA backend.

#include <cuda_runtime.h>

#include <cstddef>
#include <stdexcept>
#include <string>
#include <utility>
#include <vector>

namespace cr_cuda {

    [[noreturn]] inline void fail(cudaError_t error, const char *expression, const char *file, int line) {
        throw std::runtime_error(std::string("CUDA error ") + cudaGetErrorName(error) + " (" + cudaGetErrorString(error) +
                                 ") in " + expression + " at " + file + ":" + std::to_string(line));
    }

} // namespace cr_cuda

// Wraps every CUDA runtime call: throws std::runtime_error on failure.
#define CUDA_CHECK(expression)                                                        \
    do {                                                                              \
        const cudaError_t cuda_check_error_ = (expression);                           \
        if (cuda_check_error_ != cudaSuccess)                                         \
            ::cr_cuda::fail(cuda_check_error_, #expression, __FILE__, __LINE__);      \
    } while (0)

// After a kernel launch: catches launch errors always, and execution errors
// too when built with -DCR_CUDA_DEBUG (synchronizes, so slow).
#ifdef CR_CUDA_DEBUG
#define CUDA_CHECK_KERNEL()                                                           \
    do {                                                                              \
        CUDA_CHECK(cudaGetLastError());                                               \
        CUDA_CHECK(cudaDeviceSynchronize());                                          \
    } while (0)
#else
#define CUDA_CHECK_KERNEL() CUDA_CHECK(cudaGetLastError())
#endif

namespace cr_cuda {

    // Owns one device allocation of n elements of a trivially copyable T.
    // Move-only. Copies are synchronous (cudaMemcpy) unless a stream is given.
    template <class T>
    class DeviceBuffer {
    public:
        DeviceBuffer() = default;
        explicit DeviceBuffer(std::size_t n) { allocate(n); }
        explicit DeviceBuffer(const std::vector<T> &host) { assign(host); }
        DeviceBuffer(const DeviceBuffer &) = delete;
        DeviceBuffer &operator=(const DeviceBuffer &) = delete;
        DeviceBuffer(DeviceBuffer &&other) noexcept
            : data_(std::exchange(other.data_, nullptr)), size_(std::exchange(other.size_, 0)) {}
        DeviceBuffer &operator=(DeviceBuffer &&other) noexcept {
            if (this != &other) {
                release();
                data_ = std::exchange(other.data_, nullptr);
                size_ = std::exchange(other.size_, 0);
            }
            return *this;
        }
        ~DeviceBuffer() { release(); }

        // Discards the contents. Contents of a new allocation are undefined.
        void allocate(std::size_t n) {
            if (n == size_) return;
            release();
            if (n > 0) CUDA_CHECK(cudaMalloc(reinterpret_cast<void **>(&data_), n * sizeof(T)));
            size_ = n;
        }
        void assign(const std::vector<T> &host) {
            allocate(host.size());
            upload(host.data(), host.size());
        }
        void fill_zero() {
            if (size_ > 0) CUDA_CHECK(cudaMemset(data_, 0, size_ * sizeof(T)));
        }

        // Copies count elements starting at element offset.
        void upload(const T *host, std::size_t count, std::size_t offset = 0) {
            check_range(count, offset);
            if (count > 0) CUDA_CHECK(cudaMemcpy(data_ + offset, host, count * sizeof(T), cudaMemcpyHostToDevice));
        }
        void download(T *host, std::size_t count, std::size_t offset = 0) const {
            check_range(count, offset);
            if (count > 0) CUDA_CHECK(cudaMemcpy(host, data_ + offset, count * sizeof(T), cudaMemcpyDeviceToHost));
        }
        std::vector<T> to_host() const {
            std::vector<T> host(size_);
            download(host.data(), size_);
            return host;
        }

        T *data() noexcept { return data_; }
        const T *data() const noexcept { return data_; }
        std::size_t size() const noexcept { return size_; }
        std::size_t bytes() const noexcept { return size_ * sizeof(T); }

    private:
        void check_range(std::size_t count, std::size_t offset) const {
            if (offset > size_ || count > size_ - offset)
                throw std::out_of_range("DeviceBuffer copy out of range");
        }
        void release() noexcept {
            if (data_) cudaFree(data_); // Never throws from a destructor.
            data_ = nullptr;
            size_ = 0;
        }
        T *data_ = nullptr;
        std::size_t size_ = 0;
    };

} // namespace cr_cuda
