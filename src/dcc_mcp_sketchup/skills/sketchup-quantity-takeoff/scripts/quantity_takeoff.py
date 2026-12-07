from dcc_mcp_core.skill import run_main

from dcc_mcp_sketchup.skill_tools import bridge_main

main = bridge_main("model.quantity_takeoff", "SketchUp quantity takeoff computed.")

if __name__ == "__main__":
    run_main(main)
