// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

/*//////////////////////////////////////////////////////////////
                        INTERFACE & HELPER
//////////////////////////////////////////////////////////////*/

interface IERC20 {
    function transfer(address to, uint256 amount) external returns (bool);
    function transferFrom(address from, address to, uint256 amount) external returns (bool);
}

/*//////////////////////////////////////////////////////////////
                          ARISAN GROUP
//////////////////////////////////////////////////////////////*/

/**
 * @title ArisanGroup
 * @notice Satu kontrak = satu grup arisan. Smart contract bertindak sebagai bendahara.
 *
 * Alur:
 *  1. Anggota `join()` dan mengunci jaminan (collateral).
 *  2. Setelah slot penuh, ronde 1 dimulai otomatis.
 *  3. Tiap ronde, anggota `contribute()` sebelum tenggat.
 *  4. Setelah tenggat (atau semua sudah bayar), siapa pun boleh `drawWinner()`.
 *     - Yang telat bayar dipotong dari jaminan (+ penalti) untuk menutup pot.
 *     - Pemenang dipilih acak di antara yang belum pernah menang.
 *  5. Pemenang `claimPayout()`.
 *  6. Setelah semua ronde selesai, anggota `withdrawCollateral()`.
 *
 * CATATAN KEAMANAN (MVP / testnet):
 *  - `_random()` memakai prevrandao dan TIDAK aman untuk dana besar.
 *    Ganti dengan Chainlink VRF (override `_random` / alur request-fulfill) sebelum mainnet.
 *  - Kontrak ini belum diaudit.
 */
contract ArisanGroup {
    /*//////////////////////////////////////////////////////////////
                                TYPES
    //////////////////////////////////////////////////////////////*/

    enum Phase { Open, Active, Completed, Cancelled }

    struct Member {
        bool joined;
        bool hasWon;
        uint256 collateral;   // sisa jaminan
        uint256 missedCount;  // berapa kali telat bayar
    }

    /*//////////////////////////////////////////////////////////////
                               STORAGE
    //////////////////////////////////////////////////////////////*/

    IERC20  public immutable token;
    address public immutable creator;

    uint256 public immutable contributionAmount; // iuran per ronde
    uint256 public immutable maxMembers;         // jumlah anggota = jumlah ronde
    uint256 public immutable periodDuration;     // detik per ronde
    uint256 public immutable collateralAmount;   // jaminan per anggota
    uint256 public immutable penaltyBps;         // penalti telat bayar (basis points dari iuran)
    uint256 public immutable joinDeadline;       // batas waktu grup terisi

    Phase public phase;
    uint256 public currentRound;     // 1..maxMembers
    uint256 public roundStart;
    uint256 public roundPot;         // dana terkumpul di ronde berjalan
    uint256 public winnersCount;

    address[] public memberList;
    mapping(address => Member) public members;
    mapping(address => uint256) public claimable;               // hasil undian yang belum diambil
    mapping(uint256 => mapping(address => bool)) public paid;   // ronde => anggota => sudah bayar
    mapping(uint256 => address) public roundWinner;

    uint256 private _locked = 1;

    /*//////////////////////////////////////////////////////////////
                               EVENTS
    //////////////////////////////////////////////////////////////*/

    event Joined(address indexed member, uint256 collateral);
    event Left(address indexed member);
    event Started(uint256 startTime);
    event Contributed(uint256 indexed round, address indexed member, uint256 amount);
    event Slashed(uint256 indexed round, address indexed member, uint256 amount);
    event WinnerDrawn(uint256 indexed round, address indexed winner, uint256 pot);
    event PayoutClaimed(address indexed winner, uint256 amount);
    event CollateralWithdrawn(address indexed member, uint256 amount);
    event Completed();
    event Cancelled();

    /*//////////////////////////////////////////////////////////////
                              MODIFIERS
    //////////////////////////////////////////////////////////////*/

    modifier nonReentrant() {
        require(_locked == 1, "Reentrancy");
        _locked = 2;
        _;
        _locked = 1;
    }

    modifier onlyMember() {
        require(members[msg.sender].joined, "Bukan anggota");
        _;
    }

    /*//////////////////////////////////////////////////////////////
                             CONSTRUCTOR
    //////////////////////////////////////////////////////////////*/

    constructor(
        address _creator,
        address _token,
        uint256 _contributionAmount,
        uint256 _maxMembers,
        uint256 _periodDuration,
        uint256 _collateralAmount,
        uint256 _penaltyBps,
        uint256 _joinWindow
    ) {
        require(_token != address(0), "Token invalid");
        require(_contributionAmount > 0, "Iuran harus > 0");
        require(_maxMembers >= 2 && _maxMembers <= 50, "Anggota 2-50");
        require(_periodDuration >= 1 hours, "Periode terlalu pendek");
        // jaminan minimal 1x iuran agar slash bisa menutup 1 periode telat
        require(_collateralAmount >= _contributionAmount, "Jaminan < iuran");
        require(_penaltyBps <= 2000, "Penalti maks 20%");
        require(_joinWindow >= 1 hours, "Join window terlalu pendek");

        creator = _creator;
        token = IERC20(_token);
        contributionAmount = _contributionAmount;
        maxMembers = _maxMembers;
        periodDuration = _periodDuration;
        collateralAmount = _collateralAmount;
        penaltyBps = _penaltyBps;
        joinDeadline = block.timestamp + _joinWindow;
        phase = Phase.Open;
    }

    /*//////////////////////////////////////////////////////////////
                           FASE PENDAFTARAN
    //////////////////////////////////////////////////////////////*/

    /// @notice Bergabung ke grup dan kunci jaminan. Wajib `approve` token dulu.
    function join() external nonReentrant {
        require(phase == Phase.Open, "Pendaftaran ditutup");
        require(block.timestamp <= joinDeadline, "Lewat batas join");
        require(!members[msg.sender].joined, "Sudah bergabung");
        require(memberList.length < maxMembers, "Grup penuh");

        members[msg.sender] = Member({
            joined: true,
            hasWon: false,
            collateral: collateralAmount,
            missedCount: 0
        });
        memberList.push(msg.sender);

        _pullTokens(msg.sender, collateralAmount);
        emit Joined(msg.sender, collateralAmount);

        if (memberList.length == maxMembers) {
            _startGroup();
        }
    }

    /// @notice Keluar selama grup belum mulai. Jaminan dikembalikan penuh.
    function leave() external nonReentrant onlyMember {
        require(phase == Phase.Open, "Arisan sudah berjalan");

        uint256 amount = members[msg.sender].collateral;
        _removeMember(msg.sender);

        _pushTokens(msg.sender, amount);
        emit Left(msg.sender);
    }

    /// @notice Jika grup tidak penuh sampai batas waktu, batalkan agar jaminan bisa ditarik.
    function cancelIfNotFilled() external {
        require(phase == Phase.Open, "Bukan fase Open");
        require(block.timestamp > joinDeadline, "Masih bisa join");
        phase = Phase.Cancelled;
        emit Cancelled();
    }

    /// @notice Tarik jaminan jika grup dibatalkan.
    function withdrawIfCancelled() external nonReentrant onlyMember {
        require(phase == Phase.Cancelled, "Tidak dibatalkan");
        uint256 amount = members[msg.sender].collateral;
        require(amount > 0, "Tidak ada jaminan");
        members[msg.sender].collateral = 0;
        _pushTokens(msg.sender, amount);
        emit CollateralWithdrawn(msg.sender, amount);
    }

    /*//////////////////////////////////////////////////////////////
                              IURAN
    //////////////////////////////////////////////////////////////*/

    /// @notice Bayar iuran ronde berjalan. Wajib `approve` token dulu.
    function contribute() external nonReentrant onlyMember {
        require(phase == Phase.Active, "Arisan tidak aktif");
        require(block.timestamp < roundStart + periodDuration, "Lewat tenggat");
        require(!paid[currentRound][msg.sender], "Sudah bayar");

        paid[currentRound][msg.sender] = true;
        roundPot += contributionAmount;

        _pullTokens(msg.sender, contributionAmount);
        emit Contributed(currentRound, msg.sender, contributionAmount);
    }

    /*//////////////////////////////////////////////////////////////
                         UNDIAN & PENCAIRAN
    //////////////////////////////////////////////////////////////*/

    /// @notice Tentukan pemenang ronde ini. Siapa pun boleh memanggil.
    ///         Bisa dipanggil jika tenggat lewat ATAU semua anggota sudah bayar.
    function drawWinner() external nonReentrant {
        require(phase == Phase.Active, "Arisan tidak aktif");
        require(
            block.timestamp >= roundStart + periodDuration || _allPaid(),
            "Ronde belum selesai"
        );

        uint256 round = currentRound;

        // 1. Tutup kekurangan pot dari jaminan anggota yang telat bayar
        uint256 penalty = (contributionAmount * penaltyBps) / 10_000;
        uint256 n = memberList.length;
        for (uint256 i = 0; i < n; i++) {
            address m = memberList[i];
            if (!paid[round][m]) {
                Member storage mem = members[m];
                mem.missedCount += 1;

                uint256 owed = contributionAmount + penalty;
                uint256 taken = mem.collateral < owed ? mem.collateral : owed;
                mem.collateral -= taken;
                roundPot += taken;

                emit Slashed(round, m, taken);
            }
        }

        // 2. Pilih pemenang di antara yang belum pernah menang
        address winner = _pickWinner();
        members[winner].hasWon = true;
        roundWinner[round] = winner;
        winnersCount += 1;

        uint256 pot = roundPot;
        roundPot = 0;
        claimable[winner] += pot;

        emit WinnerDrawn(round, winner, pot);

        // 3. Lanjut ronde berikutnya atau selesai
        if (round >= maxMembers) {
            phase = Phase.Completed;
            emit Completed();
        } else {
            currentRound = round + 1;
            roundStart = block.timestamp;
        }
    }

    /// @notice Pemenang mengambil hasil undian.
    function claimPayout() external nonReentrant {
        uint256 amount = claimable[msg.sender];
        require(amount > 0, "Tidak ada yang bisa diklaim");
        claimable[msg.sender] = 0;
        _pushTokens(msg.sender, amount);
        emit PayoutClaimed(msg.sender, amount);
    }

    /// @notice Setelah arisan selesai, tarik sisa jaminan.
    function withdrawCollateral() external nonReentrant onlyMember {
        require(phase == Phase.Completed, "Arisan belum selesai");
        uint256 amount = members[msg.sender].collateral;
        require(amount > 0, "Tidak ada jaminan");
        members[msg.sender].collateral = 0;
        _pushTokens(msg.sender, amount);
        emit CollateralWithdrawn(msg.sender, amount);
    }

    /*//////////////////////////////////////////////////////////////
                               VIEW
    //////////////////////////////////////////////////////////////*/

    function memberCount() external view returns (uint256) {
        return memberList.length;
    }

    function getMembers() external view returns (address[] memory) {
        return memberList;
    }

    function roundDeadline() public view returns (uint256) {
        return phase == Phase.Active ? roundStart + periodDuration : 0;
    }

    function hasPaidThisRound(address m) external view returns (bool) {
        return paid[currentRound][m];
    }

    function _allPaid() internal view returns (bool) {
        uint256 n = memberList.length;
        for (uint256 i = 0; i < n; i++) {
            if (!paid[currentRound][memberList[i]]) return false;
        }
        return true;
    }

    /*//////////////////////////////////////////////////////////////
                              INTERNAL
    //////////////////////////////////////////////////////////////*/

    function _startGroup() internal {
        phase = Phase.Active;
        currentRound = 1;
        roundStart = block.timestamp;
        emit Started(block.timestamp);
    }

    function _removeMember(address m) internal {
        delete members[m];
        uint256 n = memberList.length;
        for (uint256 i = 0; i < n; i++) {
            if (memberList[i] == m) {
                memberList[i] = memberList[n - 1];
                memberList.pop();
                break;
            }
        }
    }

    function _pickWinner() internal view returns (address) {
        uint256 n = memberList.length;
        address[] memory eligible = new address[](n);
        uint256 count;
        for (uint256 i = 0; i < n; i++) {
            if (!members[memberList[i]].hasWon) {
                eligible[count++] = memberList[i];
            }
        }
        require(count > 0, "Tidak ada kandidat");
        return eligible[_random() % count];
    }

    /// @dev MVP SAJA. Ganti dengan Chainlink VRF untuk produksi.
    function _random() internal view virtual returns (uint256) {
        return uint256(
            keccak256(
                abi.encode(
                    block.prevrandao,
                    blockhash(block.number - 1),
                    currentRound,
                    address(this)
                )
            )
        );
    }

    /// @dev transferFrom aman: mendukung token yang tidak mengembalikan bool (mis. USDT).
    function _pullTokens(address from, uint256 amount) internal {
        (bool ok, bytes memory data) = address(token).call(
            abi.encodeWithSelector(IERC20.transferFrom.selector, from, address(this), amount)
        );
        require(ok && (data.length == 0 || abi.decode(data, (bool))), "transferFrom gagal");
    }

    function _pushTokens(address to, uint256 amount) internal {
        (bool ok, bytes memory data) = address(token).call(
            abi.encodeWithSelector(IERC20.transfer.selector, to, amount)
        );
        require(ok && (data.length == 0 || abi.decode(data, (bool))), "transfer gagal");
    }
}

/*//////////////////////////////////////////////////////////////
                          ARISAN FACTORY
//////////////////////////////////////////////////////////////*/

/// @title ArisanFactory
/// @notice Membuat dan mendaftar grup arisan baru.
contract ArisanFactory {
    address[] public allGroups;
    mapping(address => address[]) public groupsByCreator;

    event GroupCreated(address indexed group, address indexed creator, address token);

    function createGroup(
        address token,
        uint256 contributionAmount,
        uint256 maxMembers,
        uint256 periodDuration,
        uint256 collateralAmount,
        uint256 penaltyBps,
        uint256 joinWindow
    ) external returns (address) {
        ArisanGroup g = new ArisanGroup(
            msg.sender,
            token,
            contributionAmount,
            maxMembers,
            periodDuration,
            collateralAmount,
            penaltyBps,
            joinWindow
        );
        allGroups.push(address(g));
        groupsByCreator[msg.sender].push(address(g));
        emit GroupCreated(address(g), msg.sender, token);
        return address(g);
    }

    function totalGroups() external view returns (uint256) {
        return allGroups.length;
    }
}
