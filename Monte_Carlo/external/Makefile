CXX = c++
PYTHIA_CONFIG = ./pythia8318/bin/pythia8-config
PYTHIA_FLAGS = $(shell $(PYTHIA_CONFIG) --cxxflags --libs)

.PHONY: all run
all: pp_fixed_target

pp_fixed_target: pp_fixed_target.cpp
	$(CXX) $< $(PYTHIA_FLAGS) -o $@

pp_single_event: pp_single_event.cpp
	$(CXX) $< $(PYTHIA_FLAGS) -o $@

pp_channel_statistics: pp_channel_statistics.cpp
	$(CXX) $< $(PYTHIA_FLAGS) -o $@

pp_powerlaw_spectrum: pp_powerlaw_spectrum.cpp
	$(CXX) $< $(PYTHIA_FLAGS) -o $@

run: pp_fixed_target
	./pp_fixed_target

pp_rigidity_scan: pp_rigidity_scan.cpp ../../Cpp/energy_loss/field.cpp ../../Cpp/energy_loss/field.hpp
	$(CXX) $(filter %.cpp,$^) $(PYTHIA_FLAGS) -std=c++20 -o $@
