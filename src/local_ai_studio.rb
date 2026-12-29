# frozen_string_literal: true

require 'sketchup.rb'
require 'extensions.rb'

module LocalAIStudio
  EXTENSION_NAME = 'Local AI Studio 2'.freeze unless const_defined?(:EXTENSION_NAME, false)
  EXTENSION_VERSION = '2.1.0'.freeze unless const_defined?(:EXTENSION_VERSION, false)

  unless const_defined?(:EXTENSION, false)
    PLUGIN_ROOT = File.join(__dir__, 'local_ai_studio').freeze
    loader = File.join(PLUGIN_ROOT, 'main')

    EXTENSION = SketchupExtension.new(EXTENSION_NAME, loader)
    EXTENSION.description = 'Local AI Studio 2.0: Multi-mode Custom OpenAI & Local LLM Assistant (Auto, Help, Ruby/Extension Builder, 3D Object) + Local AI Render (A1111, ComfyUI, OpenAI) for SketchUp.'
    EXTENSION.version     = EXTENSION_VERSION
    EXTENSION.copyright   = '2026'
    EXTENSION.creator     = 'Local AI Studio'

    Sketchup.register_extension(EXTENSION, true)
  end
end
