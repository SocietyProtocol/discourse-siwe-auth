# frozen_string_literal: true

namespace :siwe do
  namespace :wallet do
    desc 'Give an account another wallet, as the admin page does, for when the only admin lost theirs: siwe:wallet:change[USERNAME,0x...]'
    task :change, %i[username wallet email] => :environment do |_t, args|
      user = User.find_by_username(args[:username].to_s)
      abort "No account named #{args[:username].inspect}." unless user

      emails = user.emails.reject { |email| email.end_with?('.invalid') }
      if emails.any? && !%w[keep_email remove_email].include?(args[:email])
        abort "Nothing changed. #{user.username} has the address #{emails.join(', ')}, and whoever reads mail there " \
              'can set a new password. Add ",keep_email" after the wallet if it is the right person, else ",remove_email".'
      end

      old_wallet = DiscourseSiwe::WalletChange.linked_wallet(user)
      wallet = DiscourseSiwe::WalletChange.call(user, args[:wallet], actor: Discourse.system_user,
                                                                     remove_email: args[:email] == 'remove_email')
      puts "#{user.username}: #{old_wallet || 'no wallet'} -> #{wallet}. All sessions ended."
    rescue DiscourseSiwe::WalletChange::Refused => e
      abort e.message
    end
  end
end
