# coding: utf-8
lib = File.expand_path('../lib', __FILE__)
$LOAD_PATH.unshift(lib) unless $LOAD_PATH.include?(lib)

Gem::Specification.new do |spec|
  spec.name          = 'huginn_openrouter_agent'
  spec.version       = '0.1'
  spec.authors       = ['Black Roland']
  spec.email         = ['iam@roland.black']

  spec.summary       = 'Huginn agents for the OpenRouter chat and batch APIs'
  spec.description   = 'Synchronous and batch OpenRouter LLM agents for Huginn, with structured output and configurable message history.'

  spec.homepage      = 'https://github.com/black-roland/huginn-openrouter-agent'
  spec.license       = 'MIT'

  spec.files         = Dir['LICENSE', 'README.md', 'lib/**/*']
  spec.executables   = spec.files.grep(%r{^bin/}) { |f| File.basename(f) }
  spec.test_files    = Dir['spec/**/*.rb'].reject { |f| f[%r{^spec/huginn}] }
  spec.require_paths = ['lib']

  spec.add_development_dependency 'bundler', '>= 2.1.0'
  spec.add_development_dependency 'rake', '~> 12.3.3'

  spec.add_runtime_dependency 'huginn_agent'
end
