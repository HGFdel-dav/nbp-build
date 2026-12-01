# frozen_string_literal: true
require 'xcodeproj'
require 'json'
require 'pathname'
root=File.expand_path(ARGV.fetch(0))
ios=File.join(root,'src/ios')
deps=File.join(root,'deps/GeckoBrowser')
p=Xcodeproj::Project.open(File.join(ios,'Minis.xcodeproj'))
app=p.targets.find{|t|t.name=='Minis'} or raise 'Minis target missing'
%w[MinisShare AgentWidgetExtension MinisFileProvider].each{|n|raise "Original target absent #{n}" unless p.targets.any?{|t|t.name==n}}
rel='../../deps/GeckoBrowser/Generated'
group=p.main_group.children.find{|g|g.display_name=='Gecko locked sources'} || p.main_group.new_group('Gecko locked sources',rel)
local=p.main_group.children.find{|g|g.display_name=='Minis Gecko browser'} || p.main_group.new_group('Minis Gecko browser','Agent/BrowserUse/Gecko')
def ref(group,path)
 group.files.find{|f|f.path==path} || group.new_file(path)
end
def source(target,file)
 target.source_build_phase.add_file_reference(file) unless target.source_build_phase.files_references.include?(file)
end
def addlist(settings,key,values)
 old=Array(settings[key]);settings[key]=(old+values).uniq
end
fw=p.targets.find{|t|t.name=='GeckoView'} || p.new_target(:framework,'GeckoView',:ios,'15.5')
helper=p.targets.find{|t|t.name=='Reynard Helper'} || p.new_target(:app_extension,'Reynard Helper',:ios,'15.5')
Dir.glob(File.join(deps,'Generated/Stage/GeckoView/**/*')).select{|f|File.file?(f)&&%w[.swift .m .mm .cpp .c].include?(File.extname(f))}.sort.each{|f|source(fw,ref(group,Pathname.new(f).relative_path_from(Pathname.new(File.join(deps,'Generated'))).to_s))}
source(fw,ref(group,'Stage/Helper/ExtensionBridge.mm'))
%w[Helper.swift main.m].each{|f|source(helper,ref(group,'Stage/Helper/'+f))}
Dir.glob(File.join(ios,'Agent/BrowserUse/Gecko/*')).select{|f|File.file?(f)&&%w[.swift .m .mm].include?(File.extname(f))}.sort.each{|f|source(app,ref(local,File.basename(f)))}
%w[Stage/Helper/ExtensionBridge.h Stage/GeckoView/Runtime/GeckoRuntimeBridge.h Stage/GeckoView/Support/WebRequestErrorBridge.h Config/GeckoEngineImports.h].each do |path|
 f=ref(group,path);bf=fw.headers_build_phase.files.find{|x|x.file_ref==f} || fw.headers_build_phase.add_file_reference(f)
 bf.settings={'ATTRIBUTES'=>['Public']}
end
for path in %w[Stage/LICENSE Stage/LICENSE.firefox]
 f=ref(group,path)
 fw.resources_build_phase.add_file_reference(f) unless fw.resources_build_phase.files_references.include?(f)
end
resources=ref(local,'Resources/BrowserAutomation');resources.last_known_file_type='folder'
app.resources_build_phase.add_file_reference(resources) unless app.resources_build_phase.files_references.include?(resources)
libs=%w[-lmozglue -lnss3 -lfreebl3 -lsoftokn3 -llgpllibs -lmozavcodec -lmozavutil -lgkcodecs -lmozinference]
[fw,helper].each do |target|
 target.build_configurations.each do |c|
  b=c.build_settings
  b.merge!({'SDKROOT'=>'iphoneos15.5','IPHONEOS_DEPLOYMENT_TARGET'=>'15.5','ARCHS'=>'arm64','ONLY_ACTIVE_ARCH'=>'NO','SUPPORTED_PLATFORMS'=>'iphoneos',
    'SUPPORTS_MACCATALYST'=>'NO','ENABLE_BITCODE'=>'NO','SWIFT_VERSION'=>'5.0','CLANG_ENABLE_MODULES'=>'YES','CLANG_ENABLE_OBJC_ARC'=>'YES',
    'CLANG_CXX_LANGUAGE_STANDARD'=>'gnu++20','GCC_C_LANGUAGE_STANDARD'=>'gnu17','CODE_SIGNING_ALLOWED'=>'NO','CODE_SIGNING_REQUIRED'=>'NO',
    'SKIP_INSTALL'=>'YES','GENERATE_INFOPLIST_FILE'=>'NO','PRODUCT_NAME'=>target.name,
    'GECKO_DIST'=>'$(SRCROOT)/../../deps/GeckoBrowser/Engine/dist',
    'INFOPLIST_FILE'=>"$(SRCROOT)/#{rel}/Config/#{target==fw ? 'GeckoView' : 'Helper'}-Info.plist",
    'PRODUCT_BUNDLE_IDENTIFIER'=>target==fw ? 'com.openminis.app.GeckoView' : 'com.openminis.app.GeckoHelper',
    'APPLICATION_EXTENSION_API_ONLY'=>'YES'})
  b['HEADER_SEARCH_PATHS']=['$(inherited)','$(GECKO_DIST)/include','$(GECKO_DIST)/include/GeckoView',"$(SRCROOT)/#{rel}/Stage/Helper", "$(SRCROOT)/#{rel}/Stage/GeckoView/Runtime", "$(SRCROOT)/#{rel}/Stage/GeckoView/Support", "$(SRCROOT)/#{rel}/Config"]
  b['LIBRARY_SEARCH_PATHS']=['$(inherited)','$(GECKO_DIST)/bin']
  b['FRAMEWORK_SEARCH_PATHS']=['$(inherited)','$(BUILT_PRODUCTS_DIR)']
  b['OTHER_LDFLAGS']=['$(inherited)','$(GECKO_DIST)/bin/XUL',*libs]
  b['LD_RUNPATH_SEARCH_PATHS']=['$(inherited)','@executable_path/Frameworks','@loader_path/Frameworks','@executable_path/../../Frameworks']
  if target==fw
   b['DEFINES_MODULE']='YES';b['MODULEMAP_FILE']="$(SRCROOT)/#{rel}/Config/GeckoView.modulemap"
   b['DYLIB_INSTALL_NAME_BASE']='@rpath';b['SWIFT_OBJC_INTERFACE_HEADER_NAME']='GeckoView-Swift.h'
   b.delete('SWIFT_OBJC_BRIDGING_HEADER')
  else
   b['PRODUCT_MODULE_NAME']='Reynard_Helper';b['SWIFT_OBJC_BRIDGING_HEADER']="$(SRCROOT)/#{rel}/Config/Lab-Bridging-Header.h"
   b['OTHER_LDFLAGS']<<'-Wl,-u,_NSExtensionMain'
   b['CODE_SIGN_ENTITLEMENTS']='$(SRCROOT)/Agent/BrowserUse/Gecko/GeckoHelper.entitlements'
  end
 end
end
app.build_configurations.each do |c|
 b=c.build_settings
 addlist(b,'SWIFT_ACTIVE_COMPILATION_CONDITIONS',['$(inherited)','MINIS_GECKO_BROWSER'])
 addlist(b,'GCC_PREPROCESSOR_DEFINITIONS',['$(inherited)','MINIS_GECKO_BROWSER=1'])
 b['GECKO_DIST']='$(SRCROOT)/../../deps/GeckoBrowser/Engine/dist'
 addlist(b,'HEADER_SEARCH_PATHS',["$(SRCROOT)/#{rel}/Config",'$(GECKO_DIST)/include','$(GECKO_DIST)/include/GeckoView'])
 addlist(b,'LIBRARY_SEARCH_PATHS',['$(GECKO_DIST)/bin'])
 addlist(b,'FRAMEWORK_SEARCH_PATHS',['$(BUILT_PRODUCTS_DIR)'])
 addlist(b,'OTHER_LDFLAGS',['$(GECKO_DIST)/bin/XUL',*libs,'-Wl,-export_dynamic','-Wl,-u,_MinisGeckoUIKitMain'])
 addlist(b,'LD_RUNPATH_SEARCH_PATHS',['@executable_path/Frameworks','@loader_path/Frameworks'])
end
app.add_dependency(fw) unless app.dependencies.any?{|d|d.target==fw}
app.add_dependency(helper) unless app.dependencies.any?{|d|d.target==helper}
helper.add_dependency(fw) unless helper.dependencies.any?{|d|d.target==fw}
[app,helper].each do |target|
 target.frameworks_build_phase.add_file_reference(fw.product_reference) unless target.frameworks_build_phase.files_references.include?(fw.product_reference)
end
[['Embed Gecko Framework',fw,'10'],['Embed Gecko Processes',helper,'13']].each do |name,t,dst|
 phase=app.copy_files_build_phases.find{|v|v.name==name} || app.new_copy_files_build_phase(name)
 phase.dst_subfolder_spec=dst
 bf=phase.files.find{|v|v.file_ref==t.product_reference} || phase.add_file_reference(t.product_reference)
 bf.settings={'ATTRIBUTES'=>t==fw ? ['CodeSignOnCopy','RemoveHeadersOnCopy'] : ['RemoveHeadersOnCopy']}
end
phase=app.shell_script_build_phases.find{|v|v.name=='Stage Gecko engine'} || app.new_shell_script_build_phase('Stage Gecko engine')
phase.shell_path='/bin/sh'
phase.shell_script="set -eu\npython3 \"${SRCROOT}/../../scripts/verify_gecko_engine.py\"\nexport GECKO_DIST=\"${SRCROOT}/../../deps/GeckoBrowser/Engine/dist\"\nexport GECKO_DEFAULT_THEME=\"${SRCROOT}/../../deps/GeckoBrowser/Engine/default-theme\"\nexec python3 \"${SRCROOT}/../../deps/GeckoBrowser/tools/add_gecko.py\"\n"
phase.always_out_of_date='1'
p.save
verified=Xcodeproj::Project.open(File.join(ios,'Minis.xcodeproj'))
raise 'helper product filename changed' unless verified.targets.find{|t|t.name=='Reynard Helper'}.product_reference.path=='Reynard Helper.appex'
puts JSON.generate({status:'CURRENT_APP_PROJECT_REGISTERED',targets:verified.targets.map{|t|{name:t.name,sources:t.source_build_phase.files.count}},compiled:false})
