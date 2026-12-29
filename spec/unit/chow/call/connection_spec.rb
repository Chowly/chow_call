require "spec_helper"

RSpec.describe Chow::Call::Connection do
  describe '#initialize' do
    context 'when host is missing' do
      it 'raises ArgumentError' do
        expect { subject.new }.to raise_error(ArgumentError)
      end
    end

    context 'when app is missing' do
      subject { described_class.new(host: 'http://foo.com') }

      it 'raises Chow::Call::Connection::MissingApp' do
        expect { subject }.to raise_error(Chow::Call::Connection::MissingApp)
      end
    end

    context 'when timeout is missing' do
      subject { described_class.new(host: 'http://foo.com', app: 'foo', env: 'test') }

      it 'raises Chow::Call::Connection::MissingTimeout' do
        expect { subject }.to raise_error(Chow::Call::Connection::MissingTimeout)
      end
    end

    context 'when open_timeout is nilled somehow' do
      subject { described_class.new(host: 'http://foo.com', app: 'foo', env: 'test', timeout: 5, open_timeout: nil) }

      it 'raises Chow::Call::Connection::MissingOpenTimeout' do
        expect { subject }.to raise_error(Chow::Call::Connection::MissingOpenTimeout)
      end
    end

    context 'when all arguments are set other than env' do
      subject { described_class.new(host: 'http://foo.com', app: 'pokedex', timeout: 5) }

      context 'and it is guessable' do
        before { allow_any_instance_of(described_class).to receive(:guess_env) { 'test' } }

        it { is_expected.to be }
      end

      context 'and it is NOT guessable' do
        before { allow_any_instance_of(described_class).to receive(:guess_env) { nil } }

        it 'raises Chow::Call::Connection::MissingEnv' do
          expect { subject }.to raise_error(Chow::Call::Connection::MissingEnv)
        end
      end
    end
  end

  context 'when valid arguments are provided' do
    let(:valid_arguments) { { host: 'http://foo.com', app: 'pokedex', env: 'test', timeout: 5 } }

    subject { described_class.new(**valid_arguments) }

    it { is_expected.to be }

    it 'contains User-Agent header' do
      expect(subject.headers['User-Agent']).to eql('pokedex')
    end

    it 'contains X-App-Name header' do
      expect(subject.headers['X-App-Name']).to eql('pokedex')
    end

    it 'contains X-App-Env header' do
      expect(subject.headers['X-App-Env']).to eql('test')
    end

    it 'contains timeout option' do
      expect(subject.options[:timeout]).to eql(valid_arguments[:timeout])
    end

    it 'contains open_timeout option' do
      expect(subject.options[:open_timeout]).to eql(described_class::OPEN_TIMEOUT)
    end

    context 'when open_timeout is passed' do
      let(:valid_arguments_with_open_timeout) { valid_arguments.merge(open_timeout: 2) }

      subject { described_class.new(**valid_arguments_with_open_timeout) }

      it 'contains open_timeout option' do
        expect(subject.options[:open_timeout]).to eql(valid_arguments_with_open_timeout[:open_timeout])
      end
    end

    context 'when app needs to be guessed' do
      before do
        allow(Rails).to receive(:application).and_return(app_class.new)
      end

      let(:valid_arguments_without_app) { valid_arguments.tap { |h| h.delete(:app) } }
      let(:app_class) { stub_const('WeCallTest::Application', Class.new) }

      subject { described_class.new(**valid_arguments_without_app) }

      it 'contains X-App-Name header' do
        expect(subject.headers['X-App-Name']).to eql('we-call-test')
      end

      context 'when app has only one segment' do
        let(:app_class) { stub_const('Test::Application', Class.new) }

        it 'contains X-App-Name header' do
          expect(subject.headers['X-App-Name']).to eql('test')
        end
      end
    end

    context 'with custom block' do
      subject do
        described_class.new(**valid_arguments) do |faraday|
          faraday.headers['Foo'] = 'bar'
        end
      end

      it 'sets custom headers' do
        expect(subject.headers).to include('Foo' => 'bar')
      end
    end
  end

  context 'retry settings' do
    let(:arguments) { { host: 'http://foo.com', app: 'pokedex', env: 'test', timeout: 5 } }

    it 'retries dropped connections and timeouts 3 times, 1 second apart, by default' do
      connection = described_class.new(**arguments)

      expect(retry_settings(connection)).to have_attributes(
        max: 3, interval: 1, exceptions: [Faraday::ConnectionFailed, Faraday::TimeoutError]
      )
    end

    it 'lets retry_options override the defaults and adds their exceptions' do
      connection = described_class.new(**arguments, retry_options: { max: 1, interval: 2, exceptions: [IOError] })

      expect(retry_settings(connection)).to have_attributes(
        max: 1, interval: 2, exceptions: [Faraday::ConnectionFailed, Faraday::TimeoutError, IOError]
      )
    end

    it 'installs no retry when it is turned off and no retry_options are passed' do
      allow(Chow::Call.configuration).to receive(:retry).and_return(false)

      expect(retry_handler(described_class.new(**arguments))).to be_nil
    end
  end

  context 'when another build finishes in the middle of this one' do
    let(:arguments) { { host: 'https://a.test', timeout: 15, open_timeout: 14, app: 'A', env: 'env-a' } }
    let(:other_arguments) do
      { host: 'https://b.test', timeout: 0.6, open_timeout: 0.5, app: 'B', env: 'env-b', retry_options: { max: 9, interval: 7 } }
    end

    it 'keeps its own settings' do
      connection = build_around(**arguments, retry_options: { max: 1, interval: 2 }) { described_class.new(**other_arguments) }

      expect(connection.url_prefix.to_s).to eql('https://a.test/')
      expect(connection.options.timeout).to eql(15)
      expect(connection.options.open_timeout).to eql(14)
      expect(connection.headers).to include('User-Agent' => 'A', 'X-App-Name' => 'A', 'X-App-Env' => 'env-a')
      expect(retry_settings(connection)).to have_attributes(max: 1, interval: 2)
    end

    it 'keeps the default retry when only the other build passes retry_options' do
      connection = build_around(**arguments) { described_class.new(**other_arguments) }

      expect(retry_settings(connection)).to have_attributes(max: 3, interval: 1)
    end

    it 'is not affected when the other build is refused' do
      connection = build_around(**arguments) do
        expect { described_class.new(host: 'https://b.test', app: 'B', env: 'env-b') }
          .to raise_error(Chow::Call::Connection::MissingTimeout)
      end

      expect(connection.url_prefix.to_s).to eql('https://a.test/')
      expect(connection.options.timeout).to eql(15)
    end
  end

  def retry_handler(connection)
    connection.builder.handlers.find { |handler| handler.klass == Faraday::Retry::Middleware }
  end

  def retry_settings(connection)
    retry_handler(connection).build.instance_variable_get(:@options)
  end

  # Starts a build in a thread, pauses it once it has taken its settings, runs the block, then lets it finish.
  def build_around(**settings)
    paused = Queue.new
    resume = Queue.new
    first = true
    allow(Faraday::RackBuilder).to receive(:new).and_wrap_original do |original, *args, &block|
      if first
        first = false
        paused << true
        resume.pop(timeout: 5) or raise 'the paused build was never resumed'
      end
      original.call(*args, &block)
    end

    build = Thread.new { described_class.new(**settings) }
    paused.pop(timeout: 5) or raise 'the build never paused'
    yield
    resume << true
    build.value
  end
end
