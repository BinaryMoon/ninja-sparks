require 'net/http'
require 'uri'
require 'fileutils'
require 'digest'
require 'tempfile'

module Jekyll
  # Fetch website screenshots for Liquid templates and share them across pages.
  class BrowserShotTag < Liquid::Tag
    DEFAULT_IMAGE_URL = 'https://s0.wp.com/mshots/v1/default'
    HTTP_TIMEOUT = 3
    REDIRECT_LIMIT = 3

    # Store the Liquid variable or literal URL supplied by the template.
    def initialize(tag_name, page_url, tokens)
      super
      @page_url = page_url.strip
    end

    # Remember both hits and misses so every page gets the same result this build.
    def render(context)
      resolved_url = (context[@page_url] || @page_url).strip
      return '' if resolved_url.empty?

      site = context.registers[:site]
      results = site.instance_variable_get(:@browsershot_results) || {}
      site.instance_variable_set(:@browsershot_results, results)
      return results[resolved_url] if results.key?(resolved_url)

      results[resolved_url] = screenshot_path(site, resolved_url)
    end

    private

    # Use the existing cache filename so screenshots survive across builds.
    def screenshot_path(site, url)
      options = site.config.fetch('browsershot', {})
      directory = options.fetch('cache_directory', 'cache/browsershots')
      age_limit = options.fetch('cache_age_limit', 30)
      filename = "#{Digest::MD5.hexdigest(url)}.png"
      relative_path = File.join(directory, filename)
      path = site.in_source_dir(relative_path)
      cached = File.file?(path)

      if !cached || expired?(path, age_limit)
        image = fetch_image(url)
        if image
          save_image(path, image)
          # Jekyll scans static files before rendering. Register new files for this build.
          site.static_files << Jekyll::StaticFile.new(site, site.source, directory, filename) unless cached
          cached = true
        end
      end

      cached ? "/#{relative_path}" : ''
    end

    # A placeholder means WordPress may still be generating the image. A later
    # build can check again while this build uses the last saved screenshot.
    def fetch_image(url)
      encoded_url = URI.encode_www_form_component(url.delete_prefix('https://'))
      uri = URI("https://s.wordpress.com/mshots/v1/#{encoded_url}?w=750")

      (REDIRECT_LIMIT + 1).times do
        response = Net::HTTP.start(uri.host, uri.port, use_ssl: uri.scheme == 'https',
          open_timeout: HTTP_TIMEOUT, read_timeout: HTTP_TIMEOUT, max_retries: 0) do |http|
          http.get(uri.request_uri)
        end

        if response.is_a?(Net::HTTPSuccess)
          return response.body if response.content_type&.start_with?('image/') && !response.body.to_s.empty?
          return nil
        end

        location = response['location']
        break unless response.is_a?(Net::HTTPRedirection) && location
        uri = URI.join(uri, location)
        return nil if uri.to_s.start_with?(DEFAULT_IMAGE_URL)
        break unless uri.is_a?(URI::HTTP)
      end

      Jekyll.logger.warn 'BrowserShotTag:', "Screenshot unavailable for #{url}"
      nil
    rescue IOError, SystemCallError, SocketError, Timeout::Error, OpenSSL::SSL::SSLError, URI::Error, Net::HTTPBadResponse => error
      Jekyll.logger.warn 'BrowserShotTag:', "Could not fetch #{url}: #{error.message}"
      nil
    end

    # Replace the old file only after the complete download has been written.
    def save_image(path, image)
      directory = File.dirname(path)
      FileUtils.mkdir_p(directory)
      Tempfile.create('browsershot', directory, binmode: true) do |file|
        file.write(image)
        file.close
        File.rename(file.path, path)
      end
    end

    # Expired screenshots stay on disk so they can be used during a failed refresh.
    def expired?(path, age_limit)
      Time.now - File.mtime(path) > age_limit * 86_400
    end
  end
end

# Clear remembered results before each render, including live reloads.
Jekyll::Hooks.register :site, :pre_render do |site|
  site.instance_variable_set(:@browsershot_results, {})
end

Liquid::Template.register_tag('browsershot', Jekyll::BrowserShotTag)
