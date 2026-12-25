require 'pathname'
require 'ynl'

RSpec.describe Ynl::Parser do
  def parse(filename)
    path = Pathname(__dir__) + 'fixtures' + filename
    path.open {|f| Ynl::Parser.new(f) }.parse
  end

  describe 'Generic Netlink family version' do
    it 'parses an explicit version' do
      source = StringIO.new(<<~YAML)
        name: versioned
        protocol: genetlink
        version: 2
        attribute-sets: []
      YAML

      expect(described_class.new(source).parse.version).to eq 2
    end

    it 'defaults to version 1' do
      expect(parse('ops_unified.yaml').version).to eq 1
    end
  end

  describe 'attribute values' do
    subject(:attributes) { parse('attribute_values.yaml').attribute_sets.fetch('attrs').attributes }

    it 'reserves values for unused attributes' do
      expect(attributes.map { [_1.name, _1.value] }).to eq([
        ['first', 1],
        ['third', 3],
        ['after-explicit-unused', 11],
      ])
    end
  end

  describe 'constants' do
    subject(:family) { parse('constants.yaml') }

    it 'preserves constant references in checks' do
      constant = family.consts.fetch('test-maximum-length')
      check = family.attribute_sets.fetch('attrs').attributes.first.checks.first

      expect(constant).to eq(Ynl::Models::Const.new('test-maximum-length', 4, 'Maximum payload length.'))
      expect(check).to eq(Ynl::Models::Check.new('max-len', constant))
    end

    it 'rejects values outside the YNL string-or-integer type' do
      source = StringIO.new(<<~YAML)
        name: invalid-constant
        protocol: genetlink
        definitions:
          - { name: invalid, type: const, value: true }
        attribute-sets: []
      YAML

      expect { described_class.new(source).parse }
        .to raise_error(Ynl::ParseError, /must be a string or an integer/)
    end
  end

  it 'resolves a flags-mask check to its flags definition' do
    family = parse('enums_flags.yaml')
    attribute = family.attribute_sets.fetch('attrs').attributes.find { it.name == 'masked-value' }
    check = attribute.checks.first

    expect(check.operation).to eq('flags-mask')
    expect(check.value).to equal(family.flags.fetch('flag-name'))
  end

  describe 'enum-as-flags attributes' do
    it 'retains whether each enum reference is interpreted as flags' do
      attributes = parse('enums_flags.yaml').attribute_sets.fetch('attrs').attributes

      expect(attributes.map { [_1.name, _1.enum_as_flags] }).to eq([
        ['enum-value', false],
        ['flag-values', true],
        ['more-flag-values', true],
        ['masked-value', false],
      ])
    end

    it 'requires enum-as-flags to be a boolean' do
      source = StringIO.new(<<~YAML)
        name: invalid-enum-as-flags
        protocol: genetlink
        definitions:
          - { name: modes, type: enum, entries: [first] }
        attribute-sets:
          -
            name: attrs
            attributes:
              - { name: modes, type: u32, enum: modes, enum-as-flags: invalid }
      YAML

      expect { described_class.new(source).parse }
        .to raise_error(Ynl::ParseError, /enum-as-flags must be a boolean/)
    end

    it 'requires enum-as-flags to reference an enum definition' do
      source = StringIO.new(<<~YAML)
        name: missing-enum
        protocol: genetlink
        attribute-sets:
          -
            name: attrs
            attributes:
              - { name: modes, type: u32, enum-as-flags: true }
      YAML

      expect { described_class.new(source).parse }
        .to raise_error(Ynl::ParseError, /enum-as-flags requires enum/)
    end
  end

  describe 'enum and flags definition names' do
    it 'rejects a name used by both definition types' do
      source = StringIO.new(<<~YAML)
        name: colliding-definitions
        protocol: genetlink
        definitions:
          - { name: modes, type: enum, entries: [first] }
          - { name: modes, type: flags, entries: [first] }
        attribute-sets: []
      YAML

      expect { described_class.new(source).parse }
        .to raise_error(Ynl::ParseError, /cannot be both an enum and flags/)
    end
  end

  describe 'nest-type-value attributes' do
    subject(:type) { parse('nest_type_value.yaml').attribute_sets.fetch('outer').attributes.first.type }

    it 'preserves the type-value nesting levels' do
      expect(type).to be_a Ynl::Types::NestTypeValue
      expect(type.type_values).to eq %w[policy-id attribute-id]
      expect(type.attribute_set.name).to eq 'policy'
    end

    it 'describes every type-value level in RBS' do
      expect(type.rbs_type).to eq(
        '::Hash[::Integer, ::Hash[::Integer, AttributeSets::Policy]]',
      )
    end
  end

  describe 'RBS types' do
    it 'types bitfield32 payloads as Bitfield32 values' do
      expect(Ynl::Types::Bitfield32.new.rbs_type).to eq('::Nl::Bitfield32')
    end

    it 'types binary payloads as strings' do
      expect(Ynl::Types::Binary.new.rbs_type).to eq('::String')
    end

    it 'parses binary attributes with scalar sub-types as packed arrays' do
      source = StringIO.new(<<~YAML)
        name: packed-arrays
        protocol: genetlink
        attribute-sets:
          -
            name: attrs
            attributes:
              - { name: values, type: binary, sub-type: u32, byte-order: big-endian }
      YAML

      type = described_class.new(source).parse.attribute_sets.fetch('attrs').attributes.first.type

      expect(type).to be_a(Ynl::Types::PackedArray)
      expect(type.sub_type).to eq(Ynl::Types::Scalar.new(type: 'u32', byte_order: :big))
      expect(type.rbs_type).to eq('::Array[::Integer]')
    end

    it 'types sub-message payloads as sub-message values' do
      expect(Ynl::Types::SubMessage.new.rbs_type).to eq('::Nl::Message | ::Nl::RawAttributeValue')
    end

    it 'preserves an indexed array element type' do
      type = Ynl::Types::IndexedArray.new(Ynl::Types::Scalar.new(type: 'u32', byte_order: :host))

      expect(type.rbs_type).to eq('::Array[::Integer]')
    end
  end


  describe 'sub-messages' do
    subject(:family) { parse('sub_messages.yaml') }

    it 'resolves fixed headers and attribute sets for every format' do
      formats = family.sub_messages.fetch('payload-message').formats

      expect(formats.fetch(0)).to have_attributes(
        value: 'foo',
        fixed_header: family.structs.fetch('format-header'),
        attribute_set: family.attribute_sets.fetch('payload-attrs'),
      )
      expect(formats.fetch(1)).to have_attributes(
        value: 'bar', fixed_header: nil, attribute_set: nil,
      )
    end

    it 'resolves selector enums with value-start and explicit entry values' do
      enum = family.enums.fetch('selector-kind')
      selector = family.attribute_sets.fetch('enum-attrs').attributes.find { it.name == 'kind' }

      expect(enum.entries.map { [_1.name, _1.value] }).to eq([['foo', 10], ['bar', 20]])
      expect(selector.enum).to equal(enum)
    end
  end

  describe 'fixed-size binary struct members' do
    subject(:members) { parse('fixed_struct_members.yaml').structs.fetch('outer').members }

    it 'retains binary lengths' do
      expect(members.fetch(1).type).to have_attributes(length: 3, struct: nil)
    end

    it 'resolves nested struct references' do
      expect(members.fetch(2).type.struct.name).to eq('inner')
    end
  end

  describe 'attribute subsets' do
    subject(:attributes) do
      parse('multi_attr.yaml').attribute_sets.fetch('subset').attributes.to_h { [it.name, it] }
    end

    it 'shallowly overlays definitions while retaining parent values' do
      expect(attributes.fetch('count').type).to have_attributes(type: 'u32')
      expect(attributes.fetch('count').value).to eq 1
      expect(attributes.fetch('address').type).to have_attributes(display_hint: 'ipv6')
      expect(attributes.fetch('child').type.attribute_set.name).to eq 'inner-b'
      expect(attributes.fetch('constrained').checks.map(&:operation)).to eq ['max']
    end

    it 'preserves multi-attribute cardinality overrides' do
      expect(attributes.fetch('ids')).to be_multi
      expect(attributes.fetch('ids').value).to eq 4
    end
  end

  describe 'unified enum model' do
    subject(:family) { parse('ops_unified.yaml') }

    let(:ops) { family.operations }

    # op-a is the first operation: counter advances from 0 to 1
    describe 'op-a (first do+dump operation)' do
      subject(:op) { ops.fetch('op-a') }

      it 'assigns request value 1' do
        expect(op.doit.request.value).to eq 1
      end

      it 'assigns reply value 1 (same as request in unified)' do
        expect(op.doit.reply.value).to eq 1
      end

      it 'assigns dump reply value 1' do
        expect(op.dumpit.reply.value).to eq 1
      end

      it 'assigns an empty dump request when none is specified in yaml' do
        expect(op.dumpit.request.value).to eq 1
        expect(op.dumpit.request.attributes).to be_empty
      end
    end

    # op-b-ntf: notify, counter advances from 1 to 2
    describe 'op-b-ntf (notify, auto-incremented ID)' do
      subject(:op) { ops.fetch('op-b-ntf') }

      it 'has no doit or dumpit' do
        expect(op.doit).to be_nil
        expect(op.dumpit).to be_nil
      end
    end

    # op-d: do operation after notify, counter continues from 5 → 6
    describe 'op-d (do operation after explicit-value notify)' do
      subject(:op) { ops.fetch('op-d') }

      it 'assigns request value 6' do
        expect(op.doit.request.value).to eq 6
      end

      it 'assigns reply value 6' do
        expect(op.doit.reply.value).to eq 6
      end
    end
  end

  describe 'directional enum model' do
    subject(:family) { parse('ops_directional.yaml') }

    let(:ops) { family.operations }

    # setter: do with explicit request value 10, no reply
    describe 'setter (explicit request value, no reply)' do
      subject(:op) { ops.fetch('setter') }

      it 'assigns request value 10' do
        expect(op.doit.request.value).to eq 10
      end

      it 'has no reply' do
        expect(op.doit.reply).to be_nil
      end
    end

    # getter: explicit request value 11; reply gets resp_counter=9
    # (resp_counter was 1 before ntf, ntf set it to 8 and incremented to 9)
    describe 'getter (explicit request value 11; resp_counter picks up at 9)' do
      subject(:op) { ops.fetch('getter') }

      it 'assigns request value 11' do
        expect(op.doit.request.value).to eq 11
      end

      it 'assigns reply value 9 (resp_counter after ntf)' do
        expect(op.doit.reply.value).to eq 9
      end

      it 'assigns the do request value to an implicit empty dump request' do
        expect(op.dumpit.request.value).to eq 11
        expect(op.dumpit.request.attributes).to be_empty
      end
    end

    # auto-getter: no explicit values; req_counter=12, resp_counter=10
    describe 'auto-getter (no explicit values; req_counter=12, resp_counter=10)' do
      subject(:op) { ops.fetch('auto-getter') }

      it 'assigns request value 12' do
        expect(op.doit.request.value).to eq 12
      end

      it 'assigns reply value 10' do
        expect(op.doit.reply.value).to eq 10
      end
    end

    # no-reply-setter: no explicit values, no reply — resp_counter must NOT advance
    describe 'no-reply-setter (no reply; resp_counter pauses)' do
      subject(:op) { ops.fetch('no-reply-setter') }

      it 'assigns request value 13' do
        expect(op.doit.request.value).to eq 13
      end

      it 'has no reply' do
        expect(op.doit.reply).to be_nil
      end
    end

    # after-no-reply: resp_counter should still be 11 (paused at no-reply-setter)
    describe 'after-no-reply (resp_counter resumed from paused value 11)' do
      subject(:op) { ops.fetch('after-no-reply') }

      it 'assigns request value 14' do
        expect(op.doit.request.value).to eq 14
      end

      it 'assigns reply value 11 (resp_counter did not advance for no-reply-setter)' do
        expect(op.doit.reply.value).to eq 11
      end
    end
  end

  describe 'operation flags' do
    subject(:operations) { parse('operation_flags.yaml').operations }

    it 'preserves flags as operation metadata' do
      expect(operations.fetch('global-admin').flags).to eq ['admin-perm']
      expect(operations.fetch('namespace-admin').flags).to eq ['uns-admin-perm']
    end

    it 'defaults to an empty list' do
      expect(operations.fetch('unprivileged').flags).to be_empty
    end
  end

  describe 'notifications' do
    subject(:family) { parse('notifications.yaml') }

    it 'parses and resolves multicast groups' do
      expect(family.mcast_groups.fetch('changes')).to have_attributes(
        name: 'changes',
        value: nil,
        doc: 'Object lifecycle changes.',
      )
      expect(family.mcast_groups.fetch('fixed-id').value).to eq 42
    end

    it 'parses notify operations and resolves their source operation and group' do
      notification = family.operations.fetch('object-changed').notification

      expect(notification.kind).to eq :notify
      expect(notification.message.value).to eq 2
      expect(notification.message.attributes).to be_empty
      expect(notification.source).to equal family.operations.fetch('object-get')
      expect(notification.group).to equal family.mcast_groups.fetch('changes')
    end

    it 'parses event operations with their inline message schema' do
      notification = family.operations.fetch('object-failed').notification

      expect(notification.kind).to eq :event
      expect(notification.message.value).to eq 3
      expect(notification.message.attributes).to eq %w[item-id reason]
      expect(notification.source).to be_nil
      expect(notification.group).to equal family.mcast_groups.fetch('changes')
    end

    it 'allows notifications without an explicit multicast group' do
      notification = family.operations.fetch('ungrouped-event').notification

      expect(notification.group).to be_nil
    end
  end
end
