#include "register_types.h"

#include <godot_cpp/core/class_db.hpp>
#include <godot_cpp/core/defs.hpp>
#include <godot_cpp/godot.hpp>

#include "gigant_clipmap.h"
#include "gigant_grid.h"
#include "gigant_input.h"
#include "gigant_multimesh.h"
#include "gigant_noise.h"
#include "gigant_origin.h"
#include "gigant_test_node.h"

using namespace godot;

void initialize_gigant_module(ModuleInitializationLevel p_level) {
	if (p_level != MODULE_INITIALIZATION_LEVEL_SCENE) {
		return;
	}

	// 阶段 1 第一步冒烟节点 + 第二步底层基础设施（ADR-08 ~ ADR-11），
	// 不注册任何游戏玩法系统（对齐 AGENTS.md §4）。
	GDREGISTER_CLASS(GigantTestNode);
	GDREGISTER_CLASS(GigantWorldGrid);
	GDREGISTER_CLASS(GigantLatticeNoise);
	GDREGISTER_CLASS(GigantFloatingOrigin);
	GDREGISTER_CLASS(GigantInputState);
	GDREGISTER_CLASS(GigantInputNode);
	// 阶段 1 PoC-03 核心模块（ADR-13）：MultiMesh 尾部交换与双向映射，仅 PoC 使用。
	GDREGISTER_CLASS(GigantMultiMeshPool);
	// 阶段 1 PoC-04 核心模块（ADR-14 §2）：2.5D Clipmap 地形（网格/高度瓦片/CraterStamp/重索引），
	// 仅 PoC 使用，不构成正式地形系统 API。
	GDREGISTER_CLASS(GigantClipmapTerrain);
}

void uninitialize_gigant_module(ModuleInitializationLevel p_level) {
	if (p_level != MODULE_INITIALIZATION_LEVEL_SCENE) {
		return;
	}
}

extern "C" {
// 入口符号，必须与 gigant.gdextension 中的 entry_symbol 一致。
GDExtensionBool GDE_EXPORT gigant_library_init(GDExtensionInterfaceGetProcAddress p_get_proc_address,
		GDExtensionClassLibraryPtr p_library, GDExtensionInitialization *r_initialization) {
	GDExtensionBinding::InitObject init_obj(p_get_proc_address, p_library, r_initialization);

	init_obj.register_initializer(initialize_gigant_module);
	init_obj.register_terminator(uninitialize_gigant_module);
	init_obj.set_minimum_library_initialization_level(MODULE_INITIALIZATION_LEVEL_SCENE);

	return init_obj.init();
}
}
