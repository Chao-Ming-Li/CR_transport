#pragma once

#include "field.hpp"
#include "cross_section.hpp"

namespace cr_nuclear {

    // One Field3D per selected isotope, in the same order as isotopes.
    // q=dn/dRg; gas is nH [cm^-3], dt [yr]. Cross sections come from sigma.
    // Straight-ahead approximation: kinetic energy per nucleon is unchanged,
    // using a common nucleon mass, hence Rg_d = (A_d/Z_d)/(A_p/Z_p)*Rg_p.
    // Piecewise-constant parent bins are conservatively mapped to daughter bins.
    // Products outside the rigidity domain escape; no renormalization is applied.
    // Backward Euler, parents before daughters: first-order time accuracy.
    // Includes Be10 beta decay to B10; ionization and proton reactions are omitted.
    class Solver {
    public:
        Solver(const SpatialGrid &grid, const RgGrid &Rg, const Field2D &gas, const std::vector<cross_section::Isotope> &isotopes, double dt, double helium_enhancement);
        void advance(std::vector<Field3D> &density);
        // nuclear_interval > 1 (main.cpp): advance() that also stores each species'
        // production source (q/yr, the value added as dt*source) in production[s], which
        // must have the density's shape; ghosts of production are left untouched.
        void advance_recording(std::vector<Field3D> &density, std::vector<Field3D> &production);
        // One step with the stored production instead of a new one, same arithmetic per bin:
        //   q = (q + dt*production)/(1.0 + dt*(gas*destruction + decay_rate)).
        // Destruction and decay act on the current density; only production is frozen.
        void advance_frozen(std::vector<Field3D> &density, const std::vector<Field3D> &production) const;
        // Instantaneous production and destruction (both nonnegative for q>=0),
        // in q/yr. Output fields must be separate from density and each other.
        void calculate_terms(const std::vector<Field3D> &density, std::vector<Field3D> &production, std::vector<Field3D> &loss) const;

        // Plain copies of everything advance() uses, for other backends (CUDA).
        // Transfers into (daughter d, bin l) are entries offsets[d*nRg + l] ..
        // offsets[d*nRg + l + 1] - 1, in the order advance() adds them:
        //   source = 0; source += (decay[e] ? 1.0 : gas)*rate[e]*q[parent[e]](parent_bin[e]);
        //   q = (q + dt*source)/(1.0 + dt*(gas*destruction + decay_rate)).
        // Species advance in order[]; gas is [i*nz + j]; destruction and
        // decay_rate are [s*nRg + k].
        struct Tables {
            int nR, nz, nRg, count;
            double dt;
            std::vector<int> order;
            std::vector<double> destruction, decay_rate, gas;
            std::vector<int> offsets, parent, parent_bin;
            std::vector<double> rate;
            std::vector<unsigned char> decay;
        };
        Tables tables() const;

    private:
        struct Transfer {
            int parent; // Position in the selected isotope list.
            int parent_bin, daughter_bin;
            double rate; // cm^3/yr for collisions or 1/yr for decay, including bin overlap.
            bool decay;
        };
        int nR_, nz_, nRg_, count_;
        double dt_;
        Field2D gas_;
        Field3D source_;
        std::vector<int> order_; // Selected field positions sorted in parent-to-daughter order.
        std::vector<double> decay_; // [species][rigidity], 1/yr.
        std::vector<double> destruction_; // [species][rigidity], cm^3/yr.
        std::vector<std::vector<Transfer>> transfers_; // Grouped by daughter.
        void add_production(int daughter, const std::vector<Field3D> &density, Field3D &source) const;
        void advance(std::vector<Field3D> &density, std::vector<Field3D> *production);
    };

} // namespace cr_nuclear
