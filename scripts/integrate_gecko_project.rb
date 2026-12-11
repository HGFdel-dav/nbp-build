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
# Xcodeproj serializes Swift conditions as a space-separated string, not an array.
def addconditions(settings,values)
 key='SWIFT_ACTIVE_COMPILATION_CONDITIONS'
 old=Array(settings[key]).flat_map{|v|v.split}
 settings[key]=(old+values).uniq.join(' ')
end
fw=p.targets.find{|t|t.name=='GeckoView'} || p.new_target(:framework,'GeckoView',:ios,'15.5')
helper=p.targets.find{|t|t.name=='Reynard Helper'} || p.new_target(:app_extension,'Reynard Helper',:ios,'15.5')
Dir.glob(File.join(deps,'Generated/Stage/GeckoView/**/*')).select{|f|File.file?(f)&&%w[.swift .m .mm .cpp .c].include?(File.extname(f))}.sort.each{|f|source(fw,ref(group,Pathname.new(f).relative_path_from(Pathname.new(File.join(deps,'Generated'))).to_s))}
source(fw,ref(group,'Stage/Helper/ExtensionBridge.mm'))
transport=File.join(deps,'Transport/Sources')
tg=p.main_group.children.find{|g|g.display_name=='MGB transport'} || p.main_group.new_group('MGB transport','../../deps/GeckoBrowser/Transport/Sources')
%w[MGBSystemContext.m MGBGeckoBridge.mm MGBHandshake.m MGBTransportLease.m MGBConnectionEvents.m].each{|f|raise "Missing real transport source #{f}" unless File.file?(File.join(transport,f))}
Dir.glob(File.join(transport,'MGB*.{m,mm}')).sort.each{|f|source(fw,ref(tg,File.basename(f)))}
engine_headers = %w[GeckoViewSwiftSupport.h IOSBootstrap.h]
# These headers are staged from the patched engine before CI registers this project.
engine_headers.each do |name|
  staged = File.join(deps, 'Generated/Stage/GeckoView', name)
  if ENV['MINIS_GECKO_CI_BUILD_APPROVED'] == '1' || File.exist?(File.join(deps, 'Engine/PROVENANCE.json'))
    raise "Missing staged engine header: #{name}" unless File.file?(staged)
  end
  tg.files.select { |entry| entry.path == name }.each do |stale|
    fw.headers_build_phase.files.select { |entry| entry.file_ref == stale }.each(&:remove_from_project)
    stale.remove_from_project
  end
end
public_headers=%w[MGBHandshake.h MGBHandshakeCore.h MGBTransportLease.h MGBSystemContext.h MGBGeckoBridge.h MGBIsolationPolicy.h MGBGPUActivity.h]
public_headers.each do |name|
 f=ref(tg,name);bf=fw.headers_build_phase.files.find{|x|x.file_ref==f} || fw.headers_build_phase.add_file_reference(f)
 bf.settings={'ATTRIBUTES'=>['Public']}
end
mp=File.join(deps,'Generated/Config/GeckoView.modulemap');ms=File.read(mp)
(public_headers + engine_headers).each{|h|ms=ms.sub('  export *',"  header \"#{h}\"\n  export *") unless ms.include?("header \"#{h}\"")};File.write(mp,ms)
raise 'Legacy endpoint bootstrap active' if File.read(File.join(deps,'Generated/Stage/Helper/Helper.swift')).include?('ReynardXPCListenerEndpoint')
raise 'Unsafe Helper main active' if File.read(File.join(deps,'Generated/Stage/Helper/main.m')).match?(/method_setImplementation|hook_do_nothing|dlsym|int\s+NSExtensionMain/)
%w[Helper.swift main.m].each{|f|source(helper,ref(group,'Stage/Helper/'+f))}
Dir.glob(File.join(ios,'Agent/BrowserUse/Gecko/*')).select{|f|File.file?(f)&&%w[.swift .m .mm].include?(File.extname(f))}.sort.each{|f|source(app,ref(local,File.basename(f)))}
%w[Stage/Helper/ExtensionBridge.h Stage/GeckoView/Runtime/GeckoRuntimeBridge.h Stage/GeckoView/Support/WebRequestErrorBridge.h Stage/GeckoView/GeckoViewSwiftSupport.h Stage/GeckoView/IOSBootstrap.h Config/GeckoEngineImports.h].each do |path|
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
security=p.frameworks_group.files.find{|f|f.path=='System/Library/Frameworks/Security.framework'} || p.frameworks_group.new_file('System/Library/Frameworks/Security.framework','SDKROOT')
fw.frameworks_build_phase.add_file_reference(security) unless fw.frameworks_build_phase.files_references.include?(security)
[fw,helper].each do |target|
 target.build_configurations.each do |c|
  b=c.build_settings
  b.merge!({'SDKROOT'=>'iphoneos26.0','IPHONEOS_DEPLOYMENT_TARGET'=>'15.5','ARCHS'=>'arm64','ONLY_ACTIVE_ARCH'=>'NO','SUPPORTED_PLATFORMS'=>'iphoneos',
    'SUPPORTS_MACCATALYST'=>'NO','ENABLE_BITCODE'=>'NO','SWIFT_VERSION'=>'5.0','CLANG_ENABLE_MODULES'=>'YES','CLANG_ENABLE_OBJC_ARC'=>'YES',
    'CLANG_CXX_LANGUAGE_STANDARD'=>'gnu++20','GCC_C_LANGUAGE_STANDARD'=>'gnu17','CODE_SIGNING_ALLOWED'=>'NO','CODE_SIGNING_REQUIRED'=>'NO',
    'SKIP_INSTALL'=>'YES','GENERATE_INFOPLIST_FILE'=>'NO','PRODUCT_NAME'=>target.name,
    'GECKO_DIST'=>'$(SRCROOT)/../../deps/GeckoBrowser/Engine/dist',
    'INFOPLIST_FILE'=>"$(SRCROOT)/#{rel}/Config/#{target==fw ? 'GeckoView' : 'Helper'}-Info.plist",
    'PRODUCT_BUNDLE_IDENTIFIER'=>target==fw ? 'com.openminis.app.GeckoView' : 'com.openminis.app.GeckoHelper',
    'APPLICATION_EXTENSION_API_ONLY'=>'YES'})
  b['HEADER_SEARCH_PATHS']=['$(inherited)','$(GECKO_DIST)/include','$(GECKO_DIST)/include/GeckoView',"$(SRCROOT)/#{rel}/Stage/Helper", "$(SRCROOT)/#{rel}/Stage/GeckoView/Runtime", "$(SRCROOT)/#{rel}/Stage/GeckoView/Support", "$(SRCROOT)/#{rel}/Config"]
  b['HEADER_SEARCH_PATHS'] << '$(SRCROOT)/../../deps/GeckoBrowser/Transport/Sources'
  b['LIBRARY_SEARCH_PATHS']=['$(inherited)','$(GECKO_DIST)/bin']
  b['FRAMEWORK_SEARCH_PATHS']=['$(inherited)','$(BUILT_PRODUCTS_DIR)']
  b['OTHER_LDFLAGS']=['$(inherited)','$(GECKO_DIST)/bin/XUL',*libs]
  addlist(b,'OTHER_LDFLAGS',['-Wl,-u,_MGBStartGeckoProcess']) if target==fw
  b['LD_RUNPATH_SEARCH_PATHS']=['$(inherited)','@executable_path/Frameworks','@loader_path/Frameworks','@executable_path/../../Frameworks']
  if target==fw
   b['DEFINES_MODULE']='YES';b['MODULEMAP_FILE']="$(SRCROOT)/#{rel}/Config/GeckoView.modulemap"
   b['DYLIB_INSTALL_NAME_BASE']='@rpath';b['SWIFT_OBJC_INTERFACE_HEADER_NAME']='GeckoView-Swift.h'
   b.delete('SWIFT_OBJC_BRIDGING_HEADER')
  else
   b['PRODUCT_MODULE_NAME']='Reynard_Helper';b['SWIFT_OBJC_BRIDGING_HEADER']="$(SRCROOT)/#{rel}/Config/Lab-Bridging-Header.h"
   b['OTHER_LDFLAGS']<<'-Wl,-u,_NSExtensionMain'
   b.delete('CODE_SIGN_ENTITLEMENTS') # Do not inherit R platform/no-sandbox privileges.
  end
 end
end
app.build_configurations.each do |c|
 b=c.build_settings
 addconditions(b,['$(inherited)','MINIS_GECKO_BROWSER'])
 addlist(b,'GCC_PREPROCESSOR_DEFINITIONS',['$(inherited)','MINIS_GECKO_BROWSER=1'])
 b['GECKO_DIST']='$(SRCROOT)/../../deps/GeckoBrowser/Engine/dist'
 addlist(b,'HEADER_SEARCH_PATHS',["$(SRCROOT)/#{rel}/Config",'$(GECKO_DIST)/include','$(GECKO_DIST)/include/GeckoView'])
 addlist(b,'LIBRARY_SEARCH_PATHS',['$(GECKO_DIST)/bin'])
 addlist(b,'FRAMEWORK_SEARCH_PATHS',['$(BUILT_PRODUCTS_DIR)'])
 addlist(b,'OTHER_LDFLAGS',['$(GECKO_DIST)/bin/XUL',*libs,'-Wl,-export_dynamic','-Wl,-u,_MinisGeckoUIKitMain','-Wl,-u,_MinisGeckoHasForegroundScene'])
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
# Atomos saves through a 0600 Tempfile; keep this tracked, nonsecret project reproducible.
project_file=File.join(ios,'Minis.xcodeproj','project.pbxproj')
File.chmod(0644,project_file)
raise 'Project file mode is not 0644' unless (File.stat(project_file).mode & 0777)==0644
verified=Xcodeproj::Project.open(File.join(ios,'Minis.xcodeproj'))
raise 'helper product filename changed' unless verified.targets.find{|t|t.name=='Reynard Helper'}.product_reference.path=='Reynard Helper.appex'
puts JSON.generate({status:'CURRENT_APP_PROJECT_REGISTERED',targets:verified.targets.map{|t|{name:t.name,sources:t.source_build_phase.files.count}},compiled:false})
