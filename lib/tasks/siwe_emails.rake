# frozen_string_literal: true

namespace :siwe do
  namespace :emails do
    desc 'CANNOT BE UNDONE: remove every email address from the forum; accounts with a wallet get a placeholder (dry run by default: siwe:emails:remove[false] to apply). Take a database backup first.'
    task :remove, [:dry_run] => :environment do |_t, args|
      dry_run = args[:dry_run] != 'false'
      abort 'Turn siwe_no_email on first: without it, new accounts still ask for an address.' unless SiteSetting.siwe_no_email

      # Only names and counts are printed, never an address.
      no_email = DiscourseSiwe::NoEmail
      print_list = ->(title, lines) { puts "#{title}: #{lines.size}", *lines.map { |line| "  #{line}" } }
      print_names = ->(title, users) { print_list.call(title, users.map(&:username)) }
      print_jobs = ->(title, jobs) { puts "#{title}: #{jobs.values.sum}", *jobs.map { |name, count| "  #{name}: #{count}" } }

      wallets = DiscourseSiwe::MemberAddresses.linked
      staged, accounts = no_email.accounts_with_email.partition(&:staged)
      with_wallet, without_wallet = accounts.partition { |u| wallets.key?(u.id) }
      no_email.remember_addresses
      failed = []
      unless dry_run
        failed = with_wallet.reject do |user|
          no_email.remove_from(user, wallets[user.id])
          true
        rescue ActiveRecord::ActiveRecordError
          false
        end
        no_email.remove_everywhere_else
        no_email.destroy_exports
      end
      useless_jobs, needed_jobs = no_email.jobs_with_address(remove: !dry_run)

      print_names.call(dry_run ? 'Would replace the address of' : 'Replaced the address of', with_wallet - failed)
      print_names.call('Not active (an admin can activate them on their admin page)', with_wallet.reject(&:active))
      print_names.call('Failed, left as they were', failed) if failed.any?
      print_names.call('Not done, no linked wallet (they could not sign in any more)', without_wallet)
      print_names.call('Not done, staged (made for people who only wrote by mail)', staged)
      print_jobs.call(dry_run ? 'Would remove background jobs' : 'Removed background jobs', useless_jobs)
      print_jobs.call('Background jobs with an address that still have work to do (run this again when they are done)', needed_jobs)
      print_list.call('Settings with an address, change them yourself', no_email.settings_with_address)
      print_list.call(
        "#{dry_run ? 'In the database now' : 'Still in the database'} (column: rows with an address known from an account, mail or log / rows with other text that looks like one)",
        no_email.search_database.map { |column, known, other| "#{column}: #{known} / #{other}" }
      )
      if dry_run
        puts 'Dry run: nothing changed. This cannot be undone without a copy of the database: make one, then run siwe:emails:remove[false].'
      else
        puts 'Not covered here: log files, deleted exports and backups. See "Existing accounts" in the README.'
      end
    rescue ActiveRecord::ActiveRecordError, PG::Error => e
      # The message of a database error can quote an address.
      abort "Stopped by #{e.class} at #{e.backtrace&.grep(/no_email|siwe_emails/)&.first}. It is safe to run this again."
    end
  end
end
