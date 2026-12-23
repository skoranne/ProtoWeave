# Third-party protocol models against the chip (RTL):  pip install -r requirements.txt && make -B
SIM ?= icarus
TOPLEVEL_LANG ?= verilog
R = $(PWD)/../..
VERILOG_SOURCES = $(R)/test/sram_model/RM_IHPSG13_1P_1024x32_c2_bm_bist.v $(R)/test/sram_model/RM_IHPSG13_1P_core_behavioral_bm_bist.v \
  $(R)/src/project.v $(R)/src/pw_core.v $(R)/src/pw_ro.v $(R)/src/sram_bb.v $(PWD)/tb_thirdparty.v
COMPILE_ARGS += -DFUNCTIONAL -DSIM
TOPLEVEL = tb_thirdparty
COCOTB_TEST_MODULES = test_thirdparty
include $(shell cocotb-config --makefiles)/Makefile.sim
