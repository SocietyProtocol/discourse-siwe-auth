# frozen_string_literal: true

require 'time'

module DiscourseSiwe
  # Pure helpers for reading and writing web3 identity custom fields.
  # Used by SiweAuthenticator, RefreshSiweIdentity job, and the rake task.
  module IdentityStore
    module_function

    FIELDS = %w[
      wallet_address ens_name ens_avatar
      society_badge_id society_name society_avatar society_bio
      preferred_identity society_resolved_at society_attempted_at
      wallet_unlinked_at
    ].freeze

    # Profiles are looked up at most once per RESOLVED_TTL_SECONDS. After a
    # failed lookup the next try waits FAILED_RETRY_SECONDS, so a gateway
    # outage costs one lookup per member per hour, not one per sign-in.
    RESOLVED_TTL_SECONDS = 86_400
    FAILED_RETRY_SECONDS = 3_600

    # Stores a resolved Society profile (or clears it when `society` is nil,
    # meaning the address has no profile). A failed lookup
    # (IdentityResolver::LOOKUP_FAILED) keeps the stored profile, so a gateway
    # outage never wipes a stored name or avatar; it only records the attempt
    # time (society_attempted_at). Returns false in that case.
    def store_society(user, society)
      if society == :lookup_failed
        user.custom_fields['society_attempted_at'] = Time.now.utc.iso8601
        return false
      end

      user.custom_fields['society_badge_id'] = society&.[](:badge_id)
      user.custom_fields['society_name']    = society&.[](:name)
      user.custom_fields['society_avatar']  = society&.[](:avatar)
      user.custom_fields['society_bio']     = society&.[](:bio)
      user.custom_fields['society_resolved_at'] = Time.now.utc.iso8601
      user.custom_fields['society_attempted_at'] = nil
      true
    end

    # Another wallet is linked now: nothing known about the old one stays.
    def switch_wallet(user, wallet)
      FIELDS.each { |field| user.custom_fields[field] = nil }
      user.custom_fields['wallet_address'] = wallet
    end

    # The wallet stays on record; the time tells the groups it gave from those
    # that staff give afterwards.
    def mark_unlinked(user, wallet)
      user.custom_fields['wallet_address'] ||= wallet
      user.custom_fields['wallet_unlinked_at'] = Time.now.utc.iso8601(6)
      user.save_custom_fields
    end

    def default_preference(custom_fields)
      if nonempty?(custom_fields['society_name']) then 'society'
      elsif nonempty?(custom_fields['ens_name'])  then 'ens'
      else 'wallet'
      end
    end

    def web3_identities(user)
      cf = user.custom_fields
      {
        wallet_address: cf['wallet_address'],
        ens_name: EnsResolver.normalised?(cf['ens_name']) ? cf['ens_name'] : nil,
        ens_avatar: cf['ens_avatar'],
        society_badge_id: cf['society_badge_id'],
        society_name: cf['society_name'],
        society_avatar: cf['society_avatar'],
        society_bio: cf['society_bio'],
        # Empty: the member chose nothing yet, or not since the wallet changed.
        preferred_identity: nonempty?(cf['preferred_identity']) ? cf['preferred_identity'] : default_preference(cf),
      }
    end

    def society_stale?(user)
      now = Time.now.utc
      attempted_at = parse_time(user.custom_fields['society_attempted_at'])
      return false if attempted_at && attempted_at > now - FAILED_RETRY_SECONDS

      resolved_at = parse_time(user.custom_fields['society_resolved_at'])
      resolved_at.nil? || resolved_at < now - RESOLVED_TTL_SECONDS
    end

    def parse_time(value)
      return nil if value.to_s.strip.empty?

      Time.parse(value.to_s)
    rescue ArgumentError
      nil
    end

    def nonempty?(value)
      !value.to_s.strip.empty?
    end
  end
end
