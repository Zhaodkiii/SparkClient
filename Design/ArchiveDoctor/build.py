"""Run blender --background --factory-startup --python Design/ArchiveDoctor/build.py"""
from pathlib import Path
import bpy, mathutils, math
root=Path(__file__).resolve().parent
out=root.parents[1]/'SparkClient/Projects/App/Resources'
for model in sorted(root.glob('*.glb')):
    bpy.ops.wm.read_factory_settings(use_empty=True)
    bpy.ops.import_scene.gltf(filepath=str(model))
    s=bpy.context.scene
    obj=bpy.context.active_object
    bpy.ops.object.origin_set(type='ORIGIN_GEOMETRY',center='BOUNDS')
    obj.location=(0,0,0)
    bpy.ops.wm.usd_export(filepath=str(out/f'Archive{model.stem}.usdz'),selected_objects_only=True)
    obj.rotation_euler.z=math.radians(12)
    s.render.engine='CYCLES'
    s.cycles.samples=16
    s.cycles.use_denoising=True
    s.render.film_transparent=True
    s.render.resolution_x=450
    s.render.resolution_y=720
    s.view_settings.view_transform='Khronos PBR Neutral'
    def point(o):o.rotation_euler=(-o.location).to_track_quat('-Z','Y').to_euler()
    bpy.ops.object.camera_add(location=(0,-5,.24))
    s.camera=bpy.context.object
    s.camera.data.type='ORTHO'
    s.camera.data.ortho_scale=max(obj.dimensions.z, obj.dimensions.x*1.6)*1.06
    point(s.camera)
    for loc,power in [((-3,-4,4),420),((3,-3,1),210),((1,2,3),550)]:
        bpy.ops.object.light_add(type='AREA', location=loc)
        l=bpy.context.object
        point(l)
        l.data.energy=power
        l.data.size=4
    s.world=bpy.data.worlds.new('Studio')
    s.world.color=(.35,.35,.35)
    assets=out/f'Assets.xcassets/Archive{model.stem}Portrait.imageset'
    assets.mkdir(exist_ok=True)
    (assets/'Contents.json').write_text('{"images":[{"filename":"Portrait.png","idiom":"universal","scale":"3x"}],"info":{"author":"xcode","version":1}}')
    s.render.filepath=str(assets/'Portrait.png')
    bpy.ops.render.render(write_still=True)
