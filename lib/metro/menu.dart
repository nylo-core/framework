/// The [metroMenu] is displayed when running `dart run nylo_framework:main`
/// To run a command you can call `dart run nylo_framework:main make:model my_model`
const String metroMenu = """
Metro - Nylo's Companion to Build Flutter apps by Anthony Gordon

Usage: 
    command [options] [arguments]
    
Options
    -h
    
All commands:
 
[Widget Commands]
  make:page
  make:stateful_widget
  make:stateless_widget
  make:state_managed_widget
  make:navigation_hub
  make:journey_widget
  make:bottom_sheet_modal
  make:button
  make:form

[Helper Commands]
  make:model
  make:provider
  make:api_service
  make:controller
  make:event
  make:route_guard
  make:screen_policy
  make:config
  make:interceptor
  make:command
  make:seeder
  make:playbook
  make:env
  make:key

[Project Commands]
  doctor

[Live Commands]
  live
  live:devices
  live:status
  live:run
""";
