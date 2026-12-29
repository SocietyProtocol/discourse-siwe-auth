# frozen_string_literal: true

namespace :siwe do
  namespace :wallet do
    desc 'Give an account another wallet, as the admin page does, for when the only admin lost theirs: siwe:wallet:change[USERNAME,0x...]'
    task :change, %i[username wallet] => :environment do |_t, args|
      user = User.find_by_username(args[:username].to_s)
      abort "No account named #{args[:username].inspect}." unless user

      old_wallet = DiscourseSiwe::WalletChange.linked_wallet(user)
      wallet = DiscourseSiwe::WalletChange.call(user, args[:wallet], actor: Discourse.system_user)
      puts "#{user.username}: #{old_wallet || 'no wallet'} -> #{wallet}. All sessions ended."
    rescue DiscourseSiwe::WalletChange::Refused => e
      abort e.message
    end
  end
end
