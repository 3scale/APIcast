local resty_env = require('resty.env')
local Template = require('apicast.cli.template')
local Environment = require('apicast.cli.environment')

describe('conf/nginx.conf.liquid', function ()

  local function render()
    return Template:new(Environment.new():context(), 'gateway', true)
                   :render('conf/nginx.conf.liquid')
  end

  local function contains(output, str)
    return output:find(str, 1, true) ~= nil
  end

  before_each(function()
    resty_env.set('OPENTELEMETRY', '1')
    resty_env.set('OTEL_RESOURCE_ATTRIBUTES', 'deployment.environment=staging')
    resty_env.set('OTEL_EXPORTER_OTLP_HEADERS', 'Authorization=Bearer secret')
  end)

  after_each(function()
    resty_env.set('OPENTELEMETRY', nil)
    resty_env.set('OTEL_RESOURCE_ATTRIBUTES', nil)
    resty_env.set('OTEL_EXPORTER_OTLP_HEADERS', nil)
  end)

  it('declares OTEL_* variables so that workers inherit them', function()
    local output = render()

    assert.is_true(contains(output, 'env OTEL_RESOURCE_ATTRIBUTES;'))
    assert.is_true(contains(output, 'env OTEL_EXPORTER_OTLP_HEADERS;'))
  end)

  it('does not write the value of OTEL_* variables to the config', function()
    assert.is_false(contains(render(), 'Bearer secret'))
  end)

  it('does not declare variables that are not OTEL_*', function()
    resty_env.set('NOT_AN_OTEL_VARIABLE', '1')
    finally(function() resty_env.set('NOT_AN_OTEL_VARIABLE', nil) end)

    assert.is_false(contains(render(), 'env NOT_AN_OTEL_VARIABLE;'))
  end)

  it('does not declare OTEL_* variables when OpenTelemetry is disabled', function()
    resty_env.set('OPENTELEMETRY', nil)

    assert.is_false(contains(render(), 'env OTEL_RESOURCE_ATTRIBUTES;'))
  end)

end)
