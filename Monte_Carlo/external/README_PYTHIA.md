# Local PYTHIA 8 installation

## Simple 1 TeV fixed-target example

`pp_fixed_target.cpp` generates 10000 independent inelastic collisions of a proton
with kinetic energy 1000 GeV on a stationary proton. Default decays are enabled.
Each event is written to `pp_fixed_target_events.csv` with exactly six columns:
`event_id,T_beam_GeV,nucleon1_pdg,T_nucleon1_GeV,nucleon2_pdg,T_nucleon2_GeV`.
All energies are laboratory kinetic energies in GeV. The CSV is overwritten each run.
From `external/`, run:

```sh
make
./pp_fixed_target
```

To save the terminal output, use `./pp_fixed_target > pp_fixed_target.log`.
`T_beam` at the beginning of the source sets the projectile kinetic energy;
the beam energy passed to PYTHIA includes the proton rest energy.
`N_events` sets the number of independent collisions.

The two retained nucleons are the highest-kinetic-energy final protons or
neutrons, excluding antinucleons. They are ordered by kinetic energy.
PDG 2212 denotes a proton and 2112 a neutron. Missing entries use PDG 0
and energy NaN. Neutron energies are before beta decay.

`pp_fixed_target_analysis.ipynb` preserves the previous executed proton-only
analysis. Its input cells require the old, wider CSV schema and cannot be
rerun directly on the new six-column output.

## Installation

For final-particle and channel statistics, run from `external/`:

```sh
make pp_channel_statistics
./pp_channel_statistics 10000 > pp_channel_statistics.log 2>&1
jupyter lab pp_channel_analysis.ipynb
```

The optional argument is the number of independent 1 TeV kinetic-energy
fixed-target collisions. `pp_channel_events.csv` stores each event's PYTHIA
process code and final multiplicity; `pp_channel_particles.csv` stores every
final particle, including antiparticles, with laboratory energy and momentum.
These files are overwritten each run. Default particle decays are retained.
The notebook exports process fractions, final-species statistics, final-state
composition frequencies and plots. Process fractions are conditional on
inelastic collisions; elastic scattering is not enabled. Composition classes
count final PDG species and do not represent separate matrix-element channels.

Version: 8.318. Source: https://pythia.org/releases/pythia83/pythia8318.tgz

The source tree and local C++ libraries are in `external/pythia8318`.
Configured with `./configure --cxx=c++` and compiled with `make -j4`.
No optional external packages or shell startup changes are required.
Configuration and compilation logs are in that directory as
`configure-local.log` and `build-local.log`.

From the Monte_Carlo project directory, compile and run the small fixed-target
test with:

```sh
c++ external/pythia_smoke_test.cpp $(external/pythia8318/bin/pythia8-config --cxxflags --libs) -o external/pythia_smoke_test
./external/pythia_smoke_test
```

The test generates ten inelastic proton-proton events with a stationary target
and projectile kinetic energy 1000 GeV. It counts final photons after the
generator's default decays. This checks installation and event generation;
it does not validate the physical model across the full propagation energy range.

For another C++ source, use the same flags returned by `pythia8-config`.
They include the header path, library path and runtime library search path.
Keep this directory in place: the library also needs its XML data files.
The existing `pion_decay_mc.cpp` and project Makefile have not been changed.

## Fixed-target scan on the PDE rigidity grid

From this directory, build and generate 10,000 inelastic events per bin:

```sh
make pp_rigidity_scan
./pp_rigidity_scan outputs/pp_rigidity_scan_10PV 10000 60 10 1e7
```

The scan uses the same logarithmic grid constructor as the PDE, with 60
bins spanning 10 GV–10 PV in this command. Omitting the last three arguments
selects the original 50-bin, 10 GV–1 PV grid. Pythia 8.318 initializes once at the
upper face and sets the laboratory projectile energy at each bin center
with a stationary proton target. Variable energy and both inelastic QCD
process groups are enabled. The seed is 12345.

- `summary.csv` records the grid, event counts, generation retries,
  Pythia's mixed total-minus-elastic cross section in mb, and unbinned
  leading-nucleon loss moments conditional on finding a leading nucleon.
  The cross-section API's interpolation is separate from Pythia's
  event-level choice of low- or high-energy generator.
- `kernel.csv` records bin-integrated yields per accepted inelastic
  event. Lead columns count at most one particle per event, selected
  by laboratory kinetic energy among protons and neutrons. Inclusive
  columns count all final protons, neutrons, antiprotons and antineutrons.
  The outgoing coordinate is laboratory momentum in GeV/c, equivalent
  numerically to rigidity in GV for unit charge. Neutrons are recorded
  separately before beta decay. Outgoing indices -1 and the number of bins denote
  underflow and overflow.
- `channels.csv` records the process-code counts for each incident bin.

- `solver_kernel.csv` includes the in-grid inclusive proton and neutron
  yields for daughter bins at or below the incident bin, with the
  inelastic cross section and incident bin edges. To install the table
  for the default PDE grid, run:

  ```sh
  cp outputs/pp_rigidity_scan_10PV/solver_kernel.csv ../../Cpp/energy_loss/pp_pythia8318_10PV.csv
  ```
