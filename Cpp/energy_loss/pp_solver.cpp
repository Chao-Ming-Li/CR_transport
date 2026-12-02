#include "pp_solver.hpp"
#include "cross_section.hpp"

#include <algorithm>
#include <cmath>
#include <fstream>
#include <sstream>
#include <stdexcept>
#include <string>

namespace cr_pp {

Solver::Solver(const RgGrid &rg, const Field2D &gas, double dt)
    : gas_(gas), log_width_(rg.size()), removal_(rg.size()), loss_(rg.size()), incoming_(rg.size()) {
    constexpr double mass = 0.93827; // GeV
    constexpr double threshold = 0.2797; // GeV
    constexpr double inelasticity = 0.5;
    const double c_mb = physical_constants::speed_of_light_cm_s *
        physical_constants::seconds_per_year * 1e-27;
    for (int k = 0; k < rg.size(); ++k) {
        log_width_[k] = rg.log_width(k);
        const double face = rg.face(k);
        const double kinetic = face * (face / (std::hypot(face, mass) + mass));
        if (kinetic <= threshold) continue;
        // Kafexhiu et al. (2014), Eq. (1), in mb.
        const double L = std::log(kinetic / threshold);
        const double sigma = (30.7 - 0.96 * L + 0.18 * L * L) *
            std::pow(-std::expm1(-1.9 * L), 3);
        // dT/dRg = beta for a proton, cancelling beta in the collision rate.
        const double drift = dt * c_mb * sigma * inelasticity * kinetic;
        removal_[k] = loss_[k] = drift / rg.width(k);
        if (k > 0)
            incoming_[k - 1].push_back({k, drift / rg.width(k - 1)});
    }
    // Lower face allows outflow; no incoming flux at the upper boundary.
}

Solver::Solver(const RgGrid &rg, const Field2D &gas, double dt,
               const std::filesystem::path &table)
    : gas_(gas), removal_(rg.size()), loss_(rg.size()), incoming_(rg.size()) {
    std::ifstream input(table);
    std::string line;
    if (!std::getline(input, line) ||
        line != "k,j,R_in_low_GV,R_in_high_GV,sigma_inel_mb,p_yield,n_yield")
        throw std::runtime_error("Cannot read pp kernel header: " + table.string());

    const auto matches = [](double a, double b) {
        return std::isfinite(a) && std::abs(a - b) <= 1e-10 * b;
    };
    for (int k = 0; k < rg.size(); ++k) {
        constexpr double proton_mass = 0.93827; // GeV, Pythia 8.318
        const double beta = rg.center(k) / std::hypot(rg.center(k), proton_mass);
        const double rate_factor = dt * beta * physical_constants::speed_of_light_cm_s *
            physical_constants::seconds_per_year * 1e-27; // mb to cm^2
        double sigma = 0.0;
        for (int j = 0; j <= k; ++j) {
            if (!std::getline(input, line) || std::count(line.begin(), line.end(), ',') != 6)
                throw std::runtime_error("Missing or invalid pp kernel row for incident bin " + std::to_string(k));
            std::replace(line.begin(), line.end(), ',', ' ');
            std::istringstream row(line);
            int parent, daughter;
            double lower, upper, cross_section, proton, neutron;
            if (!(row >> parent >> daughter >> lower >> upper >> cross_section >> proton >> neutron) ||
                !(row >> std::ws).eof() || parent != k || daughter != j ||
                !matches(lower, rg.face(k)) || !matches(upper, rg.face(k + 1)) ||
                !std::isfinite(cross_section) || cross_section <= 0.0 ||
                !std::isfinite(proton) || !std::isfinite(neutron) || proton < 0.0 || neutron < 0.0)
                throw std::runtime_error("Invalid pp kernel data or incompatible rigidity grid in bin " + std::to_string(k));
            if (j == 0) sigma = cross_section;
            if (!matches(cross_section, sigma))
                throw std::runtime_error("Inconsistent pp cross section in bin " + std::to_string(k));
            const double yield = proton + neutron;
            if (!std::isfinite(yield) || (j == k && yield > 1.0))
                throw std::runtime_error("Invalid pp yield in bin " + std::to_string(k));
            const double rate = rate_factor * sigma;
            loss_[k] = rate;
            if (j == k)
                removal_[k] = rate * (1.0 - yield);
            else if (yield > 0.0)
                incoming_[j].push_back({k, rate * yield * rg.width(k) / rg.width(j)});
        }
    }
    if (!(input >> std::ws).eof())
        throw std::runtime_error("pp kernel has rows beyond the configured rigidity grid");
}

double Solver::max_loss() const {
    double gas = 0.0;
    for (int i = 0; i < gas_.nR(); ++i)
        for (int j = 0; j < gas_.nz(); ++j)
            gas = std::max(gas, gas_(i, j));
    return gas * (loss_.empty() ? 0.0 : *std::max_element(loss_.begin(), loss_.end()));
}

namespace {

double face_factor(double below, double center, double above, double log_width, bool has_below, bool has_above) {
    if (center <= 0.0 || (has_below && below <= 0.0) || (has_above && above <= 0.0)) return 1.0;
    const double log_center = std::log(center);
    double left = has_below ? std::log(below) - log_center : 0.0;
    double right = has_above ? log_center - std::log(above) : 0.0;
    if (!has_below) left = right;
    if (!has_above) right = left;
    if (left * right <= 0.0) return 1.0;

    // Minmod in log-log space. Limit extreme jumps in near-vacuum tails.
    const double slope_width = std::clamp(std::abs(left) < std::abs(right) ? left : right,
                                         -10.0, 10.0);
    const double exponent = slope_width - log_width;
    const double normalization = std::abs(exponent) < 1e-8
        ? 1.0 + 0.5 * exponent
        : exponent / -std::expm1(-exponent);
    return (std::expm1(log_width) / log_width) * normalization;
}

}

void Solver::advance_continuous(Field3D &density) const {
    const int top = density.nrigidity() - 1;
#ifdef _OPENMP
#pragma omp parallel for schedule(static)
#endif
    for (int i = 0; i < gas_.nR(); ++i) {
        for (int z = 0; z < gas_.nz(); ++z) {
            const double gas = gas_(i, z);
            if (gas == 0.0) continue;
            double above_old = 0.0;
            double above_factor = 1.0;
            for (int k = top; k >= 0; --k) {
                double &q = density(k, i, z);
                const double old = q;
                // Use a one-sided slope at both ends. The upper face still has zero inflow.
                const double below = k > 0 ? density(k - 1, i, z) : 0.0;
                const double factor = face_factor(below, old, above_old, log_width_[k],
                                                  k > 0, k < top);
                if (!incoming_[k].empty()) {
                    const auto &transfer = incoming_[k].front();
                    q += gas * transfer.coefficient * above_factor * density(k + 1, i, z);
                }
                q /= 1.0 + gas * removal_[k] * factor;
                above_old = old;
                above_factor = factor;
            }
        }
    }
}

Solver::Tables Solver::tables() const {
    Tables t;
    t.continuous = !log_width_.empty();
    t.nR = gas_.nR();
    t.nz = gas_.nz();
    t.n = static_cast<int>(removal_.size());
    t.gas.resize(static_cast<std::size_t>(t.nR) * t.nz);
    for (int i = 0; i < t.nR; ++i)
        for (int j = 0; j < t.nz; ++j)
            t.gas[static_cast<std::size_t>(i) * t.nz + j] = gas_(i, j);
    t.log_width = log_width_;
    t.removal = removal_;
    t.loss = loss_;
    t.offsets.assign(1, 0);
    for (const auto &bin : incoming_) {
        for (const auto &transfer : bin) {
            t.parent.push_back(transfer.parent);
            t.coefficient.push_back(transfer.coefficient);
        }
        t.offsets.push_back(static_cast<int>(t.parent.size()));
    }
    return t;
}

void Solver::advance(Field3D &density) const {
    if (!log_width_.empty()) {
        advance_continuous(density);
        return;
    }
    // Rows are independent; within a row solve from high to low rigidity.
#ifdef _OPENMP
#pragma omp parallel for schedule(static)
#endif
    for (int i = 0; i < gas_.nR(); ++i) {
        const int nz = gas_.nz();
        const double *gas = &gas_(i, 0);
        for (int j = density.nrigidity() - 1; j >= 0; --j) {
            double *daughter = &density(j, i, 0);
            for (const auto &transfer : incoming_[j]) {
                const double *parent = &density(transfer.parent, i, 0);
                for (int z = 0; z < nz; ++z)
                    daughter[z] += gas[z] * transfer.coefficient * parent[z];
            }
            for (int z = 0; z < nz; ++z)
                daughter[z] /= 1.0 + gas[z] * removal_[j];
        }
    }
}

}
