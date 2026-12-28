require 'huginn_agent'

HuginnAgent.load 'huginn_openrouter_agent/concerns/openrouter_llm_concern'
HuginnAgent.register 'huginn_openrouter_agent/openrouter_llm_agent'
HuginnAgent.register 'huginn_openrouter_agent/openrouter_batch_llm_agent'

