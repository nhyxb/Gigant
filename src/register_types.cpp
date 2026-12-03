#include "register_types.h"

#include <godot_cpp/core/class_db.hpp>
#include <godot_cpp/core/defs.hpp>
#include <godot_cpp/godot.hpp>

#include "gigant_city.h"
#include "gigant_city_renderer.h"
#include "gigant_clipmap.h"
#include "gigant_foot_ik.h"
#include "gigant_footprint_renderer.h"
#include "gigant_impact_effects.h"
#include "gigant_giant.h"
#include "gigant_grid.h"
#include "gigant_input.h"
#include "gigant_multimesh.h"
#include "gigant_noise.h"
#include "gigant_origin.h"
#include "gigant_profile.h"
#include "gigant_soundscape.h"
#include "gigant_stream.h"
#include "gigant_terrain.h"
#include "gigant_terrain_height.h"
#include "gigant_test_node.h"
#include "gigant_world_core.h"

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
	// 仅 PoC 使用，不构成正式地形系统 API（ADR-15 §5.1：正式系统为 GigantTerrain，PoC 类存档并存）。
	GDREGISTER_CLASS(GigantClipmapTerrain);
	// 阶段 2 第一步（ADR-15）：双端质量 Profile、权威宏观高度函数、正式 toroidal Clipmap 地形、
	// 四套加载半径调度骨架 + LRU 区块缓存 + 极小物理圈静态高度场流式（ADR-05 方案 B）。
	// 不注册任何玩法系统（对齐 AGENTS.md §4）。
	GDREGISTER_CLASS(GigantQualityProfile);
	GDREGISTER_CLASS(GigantTerrainHeight);
	GDREGISTER_CLASS(GigantTerrain);
	GDREGISTER_CLASS(GigantStreamScheduler);
	// 阶段 2 第二步（ADR-16）：L1 纯 C++ 五层确定性城市生成与永久建筑 ID
	//（零场景树节点依赖；消费 GigantTerrainHeight 权威高度；经调度器后台线程安全调用）。
	GDREGISTER_CLASS(GigantCityGenerator);
	// 阶段 2 第三步（ADR-17）：分组 MultiMesh 城市渲染与 S0/S1/桥梁/浮动原点管理器。
	GDREGISTER_CLASS(GigantCityRenderer);
	GDREGISTER_CLASS(GigantWorldCore);
	GDREGISTER_CLASS(GigantGiantSimulation);
	GDREGISTER_CLASS(GigantFootIK);
	// 阶段 4 第二步（ADR-20 表现层附录）：全尺度矢量脚印。
	GDREGISTER_CLASS(GigantFootprintRenderer);
	GDREGISTER_CLASS(GigantImpactEffects);
	GDREGISTER_CLASS(GigantSoundscape);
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
