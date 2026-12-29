# frozen_string_literal: true

module DiscourseSiwe
  # Accounts without an email address (siwe_no_email). Discourse needs one row
  # per account, and never mails or matches an address under the reserved
  # domain .invalid.
  module NoEmail
    DOMAIN = 'wallet.invalid'
    REMOVED = '(removed)'

    # A person who could enter such an address would hold the one of somebody
    # else's wallet, so only a sign-in with the wallet may store it.
    module RefuseEntered
      def validate_each(record, attribute, value)
        super
        return unless value.to_s.strip.downcase.end_with?("@#{DOMAIN}")
        return if record.is_a?(UserEmail) && record.from_wallet

        record.errors.add(attribute, I18n.t('user.email.not_allowed'))
      end
    end

    # A sign-up in Discourse, where the session names the wallet that signed.
    module AcceptFromWallet
      def start
        super
        @user.primary_email.from_wallet = true if authenticated? && @auth_result.authenticator_name == 'siwe'
      end
    end

    module_function

    def address(wallet)
      "#{wallet.downcase}@#{DOMAIN}"
    end

    # Somebody may have entered the address as their own before this plugin refused
    # it. That account is somebody else's: the wallet gets another address.
    def placeholder(wallet)
      address = address(wallet)
      taken = UserEmail.where('lower(email) = :a OR lower(normalized_email) = :a', a: address).exists?
      taken ? address("#{wallet}-#{SecureRandom.hex(8)}") : address
    end

    # A placeholder belongs to the wallet. Real addresses are the member's and
    # stay, unless the caller says that they are not.
    def move_to(user, wallet, remove_real: false)
      user.user_emails.secondary.destroy_all if remove_real
      store_placeholder(user, wallet) if remove_real || user.email.end_with?("@#{DOMAIN}")
    end

    def store_placeholder(user, wallet)
      # The rules for addresses, such as the list of allowed domains, are for what people enter.
      user.primary_email.skip_validate_email = true
      user.primary_email.update!(email: placeholder(wallet))
    end

    # Text that looks like an address, for PostgreSQL and Ruby alike. The first group keeps
    # an escape out of the address: "\nann@…" in JSON, "%3Aann%40…" in a URL.
    # Not .invalid, and not picture names like logo@2x.png.
    ADDRESS = '(\\\\[bfnrt]|\\\\u[0-9a-f]{4}|%[0-9a-f]{2})?([[:alnum:]._+-]+)(?:@|%40)' \
              '(?![[:alnum:].-]*\.invalid(?:[^[:alnum:].-]|$)|[0-9.]+x\.)((?:[[:alnum:]-]+\.)+[[:alpha:]]{2,})'

    # Where Discourse itself writes addresses. The search at the end knows them from here.
    KNOWN = {
      user_emails: %i[email normalized_email],
      email_tokens: %i[email],
      email_change_requests: %i[old_email new_email],
      email_login_codes: %i[email],
      email_logs: %i[to_address cc_addresses bcc_addresses],
      skipped_email_logs: %i[to_address],
      incoming_emails: %i[from_address to_addresses cc_addresses],
      invites: %i[email],
      single_sign_on_records: %i[external_email],
      user_associated_accounts: %i[info],
      oauth2_user_infos: %i[email],
      user_histories: %i[email],
      screened_emails: %i[email]
    }.freeze

    # Of no use on a forum that never mails.
    EMPTIED = %i[email_logs skipped_email_logs incoming_emails email_tokens email_change_requests
                 email_login_codes].freeze

    # Only the address is taken out of the text. Some tables belong to other plugins or versions.
    CLEANED = {
      user_histories: %i[details context subject previous_value new_value],
      drafts: %i[data],
      chat_drafts: %i[data],
      invites: %i[custom_message description],
      reviewables: %i[payload],
      user_associated_accounts: %i[info],
      search_logs: %i[term],
      web_hook_events: %i[headers payload response_headers response_body],
      dsa_notices: %i[email],
      user_open_ids: %i[email]
    }.freeze

    def accounts_with_email
      real = UserEmail.where("email NOT LIKE '%.invalid'").select(:user_id)
      User.human_users.where(id: real).order(:id)
    end

    # Cannot be undone, like everything below.
    def remove_from(user, wallet)
      User.transaction do
        store_placeholder(user, wallet) unless user.email.end_with?('.invalid')
        user.user_emails.secondary.where("email NOT LIKE '%.invalid'").destroy_all
      end
    end

    def remove_everywhere_else
      ActiveRecord::Base.transaction do
        EMPTIED.each { |table| DB.exec("DELETE FROM #{table}") }
        # The others keep a wallet blocked.
        ScreenedEmail.where("email NOT LIKE '%.invalid'").delete_all
        UserHistory.where.not(email: nil).update_all(email: nil)
        Oauth2UserInfo.where.not(email: nil).update_all(email: nil)
        Post.with_deleted.where.not(raw_email: nil).update_all(raw_email: nil)
        # Without any address the invite would be open to everybody who has the link.
        Invite.with_deleted.where.not(email: nil).update_all(email: "removed@#{DOMAIN}")
        SingleSignOnRecord.update_all("external_email = NULL, last_payload = 'external_id=' || external_id")
        UserAssociatedAccount.where.not(provider_name: 'siwe')
                             .update_all("info = info - 'email', extra = '{}', credentials = '{}'")
        CLEANED.each { |table, columns| clean(table, columns) }
      end
    end

    def clean(table, columns)
      db = ActiveRecord::Base.connection
      return unless db.table_exists?(table)

      db.columns(table).select { |column| columns.include?(column.name.to_sym) }.each do |column|
        DB.exec(<<~SQL)
          UPDATE #{table}
          SET #{column.name} = regexp_replace(#{column.name}::text, '#{ADDRESS}', '\\1#{REMOVED}', 'gi')::#{column.sql_type}
          WHERE #{column.name}::text ~* '#{ADDRESS}'
        SQL
      end
    end

    # Files cannot be rolled back, so this is not part of the transaction above.
    # Follows UserExport.remove_old_exports, which waits two days.
    def destroy_exports
      UserExport.find_each do |export|
        UserExport.transaction do
          Post.where(topic_id: export.topic_id).find_each(&:destroy!) if export.topic_id
          export.destroy!
        end
      end
    end

    # Jobs whose arguments or error hold an address: { class name => count } of those
    # that can go (they only mail, or failed for good) and of those that still have work to do.
    def jobs_with_address(remove:)
      sets = Sidekiq::Queue.all + [Sidekiq::RetrySet.new, Sidekiq::ScheduledSet.new, Sidekiq::DeadSet.new]
      useless, needed = sets.flat_map do |set|
        set.select { |job| address?(job.value) && this_site?(job) }.map { |job| [job, set.is_a?(Sidekiq::DeadSet)] }
      end.partition { |job, dead| dead || job.klass.include?('Email') }
      useless.each { |job, _| job.delete } if remove
      [useless, needed].map { |jobs| jobs.map { |job, _| job.klass }.tally }
    end

    def this_site?(job)
      site = job.args.first.try(:[], 'current_site_id')
      site.nil? || site == RailsMultisite::ConnectionManagement.current_db
    end

    def address?(text)
      text.to_s.match?(Regexp.new(ADDRESS, Regexp::IGNORECASE))
    rescue Regexp::TimeoutError
      true # Discourse allows two seconds. Rather one too many than one that nobody hears of.
    end

    # Names only: a person has to decide about these.
    def settings_with_address
      environment = GlobalSetting.provider.keys.select { |key| address?(GlobalSetting.provider.lookup(key, nil)) }
      SiteSetting.provider.all.select { |setting| address?(setting.value) }.map(&:name).sort +
        environment.map { |key| "DISCOURSE_#{key.to_s.upcase} (environment)" }
    end

    # In a table of this database session, so that no address appears in a statement or its log.
    def remember_addresses
      found = KNOWN.flat_map do |table, columns|
        columns.map do |column|
          "SELECT lower(m[2] || '@' || m[3]) AS address FROM #{table}, regexp_matches(#{column}::text, '#{ADDRESS}', 'gi') m"
        end
      end
      DB.exec('DROP TABLE IF EXISTS pg_temp.siwe_old_addresses')
      DB.exec("CREATE TEMP TABLE siwe_old_addresses AS #{found.join(' UNION ')}")
    end

    # Reads every text and JSON column once, in every schema: Discourse keeps the
    # former tables in the schema "backup" after a restore.
    # [["public.posts.raw", rows with a remembered address, rows with other text like one], ...]
    def search_database
      db = ActiveRecord::Base.connection
      columns = DB.query_array(<<~SQL)
        SELECT table_schema, table_name, column_name
        FROM information_schema.columns JOIN information_schema.tables USING (table_schema, table_name)
        WHERE table_type = 'BASE TABLE' AND table_schema NOT IN ('pg_catalog', 'information_schema')
          AND ltrim(udt_name, '_') IN ('text', 'varchar', 'bpchar', 'citext', 'json', 'jsonb', 'hstore', 'xml', 'tsvector')
        ORDER BY 1, 2, 3
      SQL
      columns.filter_map do |schema, table, column|
        name = db.quote_column_name(column)
        counts = DB.query_array(<<~SQL).first
          SELECT count(*) FILTER (WHERE old), count(*) FILTER (WHERE NOT old)
          FROM (
            SELECT bool_or(address IS NOT NULL) AS old
            FROM #{db.quote_table_name("#{schema}.#{table}")} t
            CROSS JOIN regexp_matches(t.#{name}::text, '#{ADDRESS}', 'gi') m
            LEFT JOIN siwe_old_addresses ON address = lower(m[2] || '@' || m[3])
            WHERE strpos(t.#{name}::text, '@') > 0 OR strpos(t.#{name}::text, '%40') > 0
            GROUP BY t.ctid
          ) found
        SQL
        ["#{schema}.#{table}.#{column}", *counts] if counts.sum.positive?
      end
    end
  end
end
