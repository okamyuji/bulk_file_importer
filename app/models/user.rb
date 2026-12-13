# typed: true
# frozen_string_literal: true

class User < ApplicationRecord
  devise :database_authenticatable,
         :registerable,
         :recoverable,
         :validatable,
         :jwt_authenticatable,
         jwt_revocation_strategy: JwtDenylist

  validates :email, length: { maximum: 255 }
  validates :name, presence: true, length: { maximum: 50 }
  validates :password, format: { without: /\0/ }, allow_nil: true

  has_many :file_imports, dependent: :destroy

  # bcryptはNULを含む文字列で例外を出すため、ハッシュを作らずに検証で弾く。
  def password=(value)
    value.to_s.include?("\0") ? @password = value : super
  end

  def valid_password?(password)
    !password.to_s.include?("\0") && super
  end
end
