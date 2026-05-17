# ---------------------------------------------------------------------------
# darkspace — Linux build (x64), server-only
#
# Builds:
#   Bin/Linux-x64/<config>/libDarkSpace[D].a   (intermediate game-logic lib)
#   <PALESTAR_ROOT>/build/Linux-x64/<config>/DarkSpaceServer[D]   (final)
#
# Scope: only what's needed to produce the dedicated server binary.  Game
# client, tools, Gadgets sublib, etc. are not built here.
#
# Depends on the medusa libs (Medusa, Network, World, GCQ, Render3D,
# lua51) being available under ../medusa/Bin/Linux-x64/<config>/.  Running
# `make` here recurses into ../medusa first to keep them up to date.
#
# Usage:
#   make                    # CONFIG=Release, recurses into medusa then
#                           # builds libDarkSpace + DarkSpaceServer
#   make CONFIG=Debug       # debug variant; D suffix on all artefacts
#   make darkspace          # libDarkSpace.a only (no server link)
#   make server             # server binary only (assumes lib built)
#   make -j8                # parallel
#   make clean              # nuke obj/ + Bin/Linux-x64/ + the final binary
# ---------------------------------------------------------------------------

CONFIG    ?= Release
PLATFORM  := Linux-x64

# Repo root — final binary lands here under build/<PLATFORM>/<CONFIG>/.
# Resolved relative to this Makefile's location so `make -C` from anywhere
# does the right thing.
ROOT_DIR  := $(abspath $(dir $(lastword $(MAKEFILE_LIST)))..)

MEDUSA_DIR := $(ROOT_DIR)/medusa
MEDUSA_LIB := $(MEDUSA_DIR)/Bin/$(PLATFORM)/$(CONFIG)

# Toolchain
CC        := gcc
CXX       := g++
AR        := ar

ARCH_FLAGS := -m64

# Include search paths.
# -I.                          darkspace root (DarkSpace/ headers etc.)
# -I$(MEDUSA_DIR)              all medusa engine headers via Audio/, World/, ...
# -I$(MEDUSA_DIR)/ThirdParty/LuaJIT/src  lua headers (lua.h, lauxlib.h)
INC_FLAGS := -I. -I$(MEDUSA_DIR) -I$(MEDUSA_DIR)/ThirdParty/LuaJIT/src

# Same warning matrix as medusa/Makefile.  Tune later.
WARN_FLAGS_COMMON := -Wall \
                     -Wno-unused-parameter \
                     -Wno-unused-variable \
                     -Wno-unused-function \
                     -Wno-unused-but-set-variable \
                     -Wno-sign-compare \
                     -Wno-deprecated-declarations \
                     -Wno-write-strings \
                     -Wno-multichar \
                     -Wno-parentheses \
                     -Wno-unknown-pragmas \
                     -Wno-comment \
                     -Wno-misleading-indentation
WARN_FLAGS_CXX := $(WARN_FLAGS_COMMON) \
                  -Wno-reorder \
                  -Wno-class-memaccess \
                  -Wno-overloaded-virtual

ifeq ($(CONFIG),Debug)
  CFG_FLAGS  := -g -O0 -D_DEBUG
  LIB_SUFFIX := D
else ifeq ($(CONFIG),Release)
  CFG_FLAGS  := -O2 -g -DNDEBUG
  LIB_SUFFIX :=
else
  $(error CONFIG must be Debug or Release (got '$(CONFIG)'))
endif

# ASAN=1 — pair with `make -C ../medusa ASAN=1`.  Slows binary ~2x and
# bloats RAM ~3x but pinpoints heap UB (double-free, UAF, OOB) the moment
# it happens with stacks of both frees and the original alloc.  Run with
# `ASAN_OPTIONS=abort_on_error=1:detect_leaks=0 ./DarkSpaceServer config.ini`
# (detect_leaks off — engine cleanup is intentionally lax on shutdown).
ifeq ($(ASAN),1)
  CFG_FLAGS    += -fsanitize=address -fno-omit-frame-pointer
  ASAN_LDFLAGS := -fsanitize=address
else
  ASAN_LDFLAGS :=
endif

COMMON_FLAGS := $(ARCH_FLAGS) $(CFG_FLAGS) $(INC_FLAGS) \
                -fno-strict-aliasing \
                -fPIC
# Default visibility (NOT -fvisibility=hidden) so libGadgets.so can
# resolve its undefined refs against the server binary at dlopen time.
# See medusa/Makefile comment for the full rationale.

CFLAGS   := $(COMMON_FLAGS) $(WARN_FLAGS_COMMON)
CXXFLAGS := $(COMMON_FLAGS) $(WARN_FLAGS_CXX) -std=c++17
ARFLAGS  := rcs

OUT_DIR    := Bin/$(PLATFORM)/$(CONFIG)
OBJ_DIR    := obj/$(PLATFORM)/$(CONFIG)
DELIVER    := $(ROOT_DIR)/build/$(PLATFORM)/$(CONFIG)

# ---------------------------------------------------------------------------
# Source discovery
# ---------------------------------------------------------------------------

# libDarkSpace — all the .cpp files in DarkSpace/.  Glob-based, drift-proof.
DARKSPACE_SRC := $(wildcard DarkSpace/*.cpp)
DARKSPACE_OBJ := $(DARKSPACE_SRC:%.cpp=$(OBJ_DIR)/%.o)

# Gadgets — produces libGadgets.so, which the server dlopens at startup
# via `Library LIB_GADGETS("libGadgets.so", true)` in GameDll.cpp.  Three
# files of factory registrations (gadgets, ships, weapons) for every
# concrete class the metaverse data references.  Without this .so, the
# server's LIB_GADGETS constructor calls exit(1) at startup, OR if the
# linker dropped GameDll.o (no external refs), the dlopen never happens
# but the factories aren't registered either — and .wob loads fail when
# resolving e.g. PlanetTerran's class key.
GADGETS_SRC := $(wildcard Gadgets/*.cpp)
GADGETS_OBJ := $(GADGETS_SRC:%.cpp=$(OBJ_DIR)/%.o)

# Server is a single .cpp linking against everything below.
SERVER_SRC := DarkSpaceServer/DarkSpaceServer.cpp
SERVER_OBJ := $(SERVER_SRC:%.cpp=$(OBJ_DIR)/%.o)

# ---------------------------------------------------------------------------
# Targets
# ---------------------------------------------------------------------------

LIB_DARKSPACE := $(OUT_DIR)/libDarkSpace$(LIB_SUFFIX).a
LIB_GADGETS_SO_INT := $(OUT_DIR)/libGadgets$(LIB_SUFFIX).so
LIB_GADGETS_SO     := $(DELIVER)/libGadgets$(LIB_SUFFIX).so

# Final server binary (post-install in /build).  Intermediate binary lives
# in OUT_DIR; we copy to DELIVER once it links so /build/ stays pristine.
SERVER_BIN_INT := $(OUT_DIR)/DarkSpaceServer$(LIB_SUFFIX)
SERVER_BIN     := $(DELIVER)/DarkSpaceServer$(LIB_SUFFIX)

# Link line for the server binary.
#
# Every engine lib that has IMPLEMENT_FACTORY / IMPLEMENT_LIGHT_FACTORY
# static initialiser registrations needs --whole-archive.  Those factory
# globals (FACTORY_XXX) have no symbol references from outside their TU,
# so without --whole-archive the linker drops the .o files and the
# factories never register — .wob loads then fail with "class key not
# found".
#
# Which libs need it: libDarkSpace (game logic), libRender3D (scene-graph
# Node* types: NodeSound, NodeSpin, NodeScale, NodeScene, NodeParticle-
# System, NodeBooleanTime, ...), libWorld (Noun/Verb/Trait factories),
# libGCQ (Meta/process factories).  libMedusa hosts the Factory machinery
# itself and is referenced by name from everywhere so its .o files get
# pulled in normally — same for liblua51 (linked by Lua C API calls).
#
# --start-group / --end-group around all of them so mutual back-edges
# (libWorld → NodeFlare from libRender3D, etc.) resolve via rescan.
#
# -lpthread / -ldl are POSIX system libs.  -ldl in particular needed by
# medusa/Standard/Library.cpp's dlopen for the LIB_GADGETS shared lib.
LINK_LIBS := -L$(OUT_DIR) -L$(MEDUSA_LIB) \
             -Wl,--whole-archive \
             -lDarkSpace$(LIB_SUFFIX) \
             -lRender3D$(LIB_SUFFIX) \
             -lWorld$(LIB_SUFFIX) \
             -lGCQ$(LIB_SUFFIX) \
             -Wl,--no-whole-archive \
             -Wl,--start-group \
             -lNetwork$(LIB_SUFFIX) \
             -lMedusa$(LIB_SUFFIX) \
             -llua51$(LIB_SUFFIX) \
             -Wl,--end-group \
             -lpthread -ldl

.PHONY: all clean darkspace gadgets server medusa-libs info
.DEFAULT_GOAL := all

# Default: ensure medusa libs are current, then build everything we own
# (libDarkSpace.a, libGadgets.so, the server binary, plus the runtime
# config.ini staged next to them in Bin/Linux-x64/<config>/).
all: medusa-libs $(LIB_DARKSPACE) $(LIB_GADGETS_SO_INT) $(SERVER_BIN_INT)

# Convenience aliases.
darkspace: $(LIB_DARKSPACE)
gadgets:   $(LIB_GADGETS_SO_INT)
server:    $(SERVER_BIN_INT)

# Recurse into ../medusa.  We pass CONFIG through so Debug builds get the
# D-suffixed libs.  Run unconditionally — medusa's own Makefile is
# incremental, so this is fast when nothing changed.
medusa-libs:
	@echo "  RUN   make -C $(MEDUSA_DIR) CONFIG=$(CONFIG) ASAN=$(ASAN)"
	@$(MAKE) -C $(MEDUSA_DIR) CONFIG=$(CONFIG) ASAN=$(ASAN) --no-print-directory

# Archive the game-logic lib.
$(LIB_DARKSPACE): $(DARKSPACE_OBJ) | $(OUT_DIR)
	@echo "  AR    $@"
	@$(AR) $(ARFLAGS) $@ $^

# Build libGadgets.so as a shared lib.  No medusa libs linked in here —
# its references to engine classes (NounPlanet, GadgetDrive, etc.)
# resolve at dlopen time against the server binary's symbol table (which
# is why the server links with -rdynamic).  -Wl,--unresolved-symbols=
# ignore-all keeps the link clean despite those deliberate undef refs.
$(LIB_GADGETS_SO_INT): $(GADGETS_OBJ) | $(OUT_DIR)
	@echo "  LINK  $@ (shared)"
	@$(CXX) $(ARCH_FLAGS) $(ASAN_LDFLAGS) -shared \
	    -Wl,--unresolved-symbols=ignore-all \
	    -Wl,-soname,libGadgets$(LIB_SUFFIX).so \
	    -o $@ $(GADGETS_OBJ)

# Link the server.
#  -rdynamic              export server symbols so libGadgets.so can
#                         resolve its undefined refs at dlopen time.
#  -Wl,-rpath,$$ORIGIN    server auto-finds libGadgets.so in its own
#                         directory — no LD_LIBRARY_PATH needed.
# $$ORIGIN is escaped from Make (so it reaches the linker as $ORIGIN)
# and from the shell (the linker sees a literal '$ORIGIN' token that the
# dynamic loader expands at runtime to the binary's directory).
$(SERVER_BIN_INT): $(SERVER_OBJ) $(LIB_DARKSPACE) $(LIB_GADGETS_SO_INT) medusa-libs | $(OUT_DIR)
	@echo "  LINK  $@"
	@$(CXX) $(ARCH_FLAGS) $(ASAN_LDFLAGS) $(SERVER_OBJ) -o $@ \
	    -Wl,-rpath,'$$ORIGIN' \
	    -rdynamic \
	    $(LINK_LIBS)

# Compile rules — same shape as medusa/Makefile.  Makefile is a hard
# prereq so flag edits invalidate stale .o files (see comment in
# medusa/Makefile for the rationale).
$(OBJ_DIR)/%.o: %.cpp Makefile
	@mkdir -p $(dir $@)
	@echo "  CXX   $<"
	@$(CXX) $(CXXFLAGS) -MMD -MP -c -o $@ $<

$(OBJ_DIR)/%.o: %.c Makefile
	@mkdir -p $(dir $@)
	@echo "  CC    $<"
	@$(CC) $(CFLAGS) -MMD -MP -c -o $@ $<

$(OUT_DIR):
	@mkdir -p $@

clean:
	@echo "  RM    obj/ Bin/$(PLATFORM)/"
	@rm -rf obj Bin/$(PLATFORM)

info:
	@echo "CONFIG       = $(CONFIG)"
	@echo "PLATFORM     = $(PLATFORM)"
	@echo "ROOT_DIR     = $(ROOT_DIR)"
	@echo "MEDUSA_DIR   = $(MEDUSA_DIR)"
	@echo "OUT_DIR      = $(OUT_DIR)"
	@echo "OBJ_DIR      = $(OBJ_DIR)"
	@echo "DELIVER      = $(DELIVER)"
	@echo "LIB_SUFFIX   = $(LIB_SUFFIX)"
	@echo "DARKSPACE_SRC= $(words $(DARKSPACE_SRC)) files"
	@echo "SERVER_BIN   = $(SERVER_BIN)"

# Auto-generated header dependencies (created by -MMD -MP above).
-include $(DARKSPACE_OBJ:.o=.d) $(SERVER_OBJ:.o=.d)
