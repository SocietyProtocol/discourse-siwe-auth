# frozen_string_literal: true

namespace :siwe do
  namespace :emails do
    desc 'CANNOT BE UNDONE: replace the email address of every account that has a wallet with a placeholder (dry run by default: siwe:emails:remove[false] to apply). Take a database backup first.'
    task :remove, [:dry_run] => :environment do |_t, args|
      dry_run = args[:dry_run] != 'false'
      abort 'Turn siwe_no_email on first: without it, new accounts still ask for an address.' unless SiteSetting.siwe_no_email

      # Only usernames and counts are printed, never an address.
      print_names = ->(title, users) { puts "#{title}: #{users.size}", *users.map { |u| "  #{u.username}" } }

      wallets = DiscourseSiwe::MemberAddresses.linked
      with_wallet, without_wallet = DiscourseSiwe::NoEmail.accounts_with_email.partition { |u| wallets.key?(u.id) }
      failed = []
      unless dry_run
        failed = with_wallet.reject do |user|
          DiscourseSiwe::NoEmail.remove_from(user, wallets[user.id])
          true
        rescue ActiveRecord::ActiveRecordError
          false
        end
      end

      print_names.call(dry_run ? 'Would replace the address of' : 'Replaced the address of', with_wallet - failed)
      print_names.call('Failed, left as they were', failed) if failed.any?
      print_names.call('Refused, no linked wallet (they could not sign in any more)', without_wallet)
      print_names.call('Not active (an admin can activate them on their admin page)', with_wallet.reject(&:active))
      puts 'Dry run: nothing changed. This cannot be undone without a copy of the database: make one, then run siwe:emails:remove[false].' if dry_run
    end
  end
end
