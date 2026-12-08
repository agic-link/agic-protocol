// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {AgicVault} from "../../src/AgicVault.sol";
import {PoolRegistry} from "../../src/PoolRegistry.sol";
import {AaveV3Adapter} from "../../src/adapters/AaveV3Adapter.sol";
import {CompoundV3Adapter} from "../../src/adapters/CompoundV3Adapter.sol";
import {IComet} from "../../src/adapters/CompoundV3Adapter.sol";

/// @notice Base 主网 fork 集成测试。设置 BASE_RPC_URL 后运行：
///         forge test --match-path "test/fork/*" -vv
contract BaseForkTest is Test {
    uint256 internal constant BASE_CHAIN_ID = 8453;

    address internal constant WETH = 0x4200000000000000000000000000000000000006;
    address internal constant USDC = 0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913;

    // Aave V3 on Base
    address internal constant AAVE_POOL = 0xA238Dd80C259a72e81d7e4664a9801593F98d1c5;
    address internal constant A_BAS_WETH = 0xD4a0e0b9149BCee3C920d2E00b5dE09138fd8bb7;
    address internal constant A_BAS_USDC = 0x4e65fE4DbA92790696d040ac24Aa414708F5c0AB;

    // Compound V3 (Comet) USDC on Base
    address internal constant COMET_USDC = 0xb125E6687d4313864e53df431d5425969c15Eb2F;

    address internal admin = makeAddr("admin");
    address internal alice = makeAddr("alice");
    address internal treasury = makeAddr("treasury");

    bool internal forked;

    function setUp() public virtual {
        string memory rpc = vm.envOr("BASE_RPC_URL", string(""));
        if (bytes(rpc).length == 0) return;
        vm.createSelectFork(rpc);
        require(block.chainid == BASE_CHAIN_ID, "not Base");
        forked = true;
    }

    modifier onlyFork() {
        if (!forked) {
            vm.skip(true);
            return;
        }
        _;
    }

    /* ----------------------------- helpers ----------------------------- */

    function _newVault(address asset_) internal returns (AgicVault vault, PoolRegistry registry) {
        registry = new PoolRegistry(admin);
        vault = new AgicVault(IERC20(asset_), "AGIC", "ag", registry, admin, treasury, 1_000);
    }

    function _addSource(AgicVault vault, PoolRegistry registry, address source) internal {
        vm.startPrank(admin);
        registry.listPool(address(vault), source, type(uint96).max);
        vault.addSource(source);
        vm.stopPrank();
    }

    function _deposit(address vault, address asset_, uint256 amount) internal returns (uint256 shares) {
        deal(asset_, alice, amount);
        vm.startPrank(alice);
        IERC20(asset_).approve(vault, amount);
        shares = AgicVault(vault).deposit(amount, alice);
        vm.stopPrank();
    }

    function _rebalance(address vault, address source, int256 delta) internal {
        AgicVault.RebalanceCall[] memory calls = new AgicVault.RebalanceCall[](1);
        calls[0] = AgicVault.RebalanceCall({source: source, delta: delta});
        vm.prank(admin);
        AgicVault(vault).rebalance(calls);
    }

    function _warp(uint256 seconds_) internal {
        vm.warp(block.timestamp + seconds_);
        vm.roll(block.number + seconds_ / 2); // Base ~2s 出块
    }

    /* ------------------------------ tests ------------------------------ */

    function test_fork_aave_weth_deposit_and_redeem() public onlyFork {
        (AgicVault vault, PoolRegistry registry) = _newVault(WETH);
        AaveV3Adapter adapter = new AaveV3Adapter(address(vault), AAVE_POOL, WETH, A_BAS_WETH);
        _addSource(vault, registry, address(adapter));

        uint256 amount = 10e18;
        uint256 shares = _deposit(address(vault), WETH, amount);
        _rebalance(address(vault), address(adapter), 8e18);

        assertGt(IERC20(A_BAS_WETH).balanceOf(address(adapter)), 0);
        assertApproxEqAbs(vault.totalAssets(), amount, 5); // 4626 换算的 wei 级舍入

        _warp(30 days);

        uint256 nav = vault.totalAssets();
        assertGe(nav + 1, amount); // 利息非负

        vm.prank(alice);
        uint256 out = vault.redeem(shares, alice, alice);
        assertGe(out + 2, amount);
        // Aave 的 aToken 余额按 ray 记账，全量取出后可能留 1 wei 尘埃
        assertLe(IERC20(A_BAS_WETH).balanceOf(address(adapter)), 2);
    }

    function test_fork_aave_usdc_deposit_and_redeem() public onlyFork {
        (AgicVault vault, PoolRegistry registry) = _newVault(USDC);
        AaveV3Adapter adapter = new AaveV3Adapter(address(vault), AAVE_POOL, USDC, A_BAS_USDC);
        _addSource(vault, registry, address(adapter));

        uint256 amount = 1_000e6;
        uint256 shares = _deposit(address(vault), USDC, amount);
        _rebalance(address(vault), address(adapter), 900e6);

        assertGt(IERC20(A_BAS_USDC).balanceOf(address(adapter)), 0);
        assertApproxEqAbs(vault.totalAssets(), amount, 5); // 4626 换算的 wei 级舍入

        _warp(30 days);

        vm.prank(alice);
        uint256 out = vault.redeem(shares, alice, alice);
        assertGe(out + 2, amount);
    }

    function test_fork_compound_usdc_deposit_and_redeem() public onlyFork {
        (AgicVault vault, PoolRegistry registry) = _newVault(USDC);
        CompoundV3Adapter adapter = new CompoundV3Adapter(address(vault), COMET_USDC, USDC);
        _addSource(vault, registry, address(adapter));

        uint256 amount = 1_000e6;
        uint256 shares = _deposit(address(vault), USDC, amount);
        _rebalance(address(vault), address(adapter), 900e6);

        assertGt(IComet(COMET_USDC).balanceOf(address(adapter)), 0);

        _warp(30 days);

        vm.prank(alice);
        uint256 out = vault.redeem(shares, alice, alice);
        assertGe(out + 2, amount);
        assertEq(IComet(COMET_USDC).balanceOf(address(adapter)), 0);
    }

    function test_fork_max_withdraw_tracks_pool_liquidity() public onlyFork {
        (AgicVault vault, PoolRegistry registry) = _newVault(USDC);
        AaveV3Adapter adapter = new AaveV3Adapter(address(vault), AAVE_POOL, USDC, A_BAS_USDC);
        _addSource(vault, registry, address(adapter));

        uint256 shares = _deposit(address(vault), USDC, 1_000e6);
        _rebalance(address(vault), address(adapter), 1_000e6);

        assertApproxEqAbs(vault.maxWithdraw(alice), 1_000e6, 2);
        assertGt(vault.maxWithdraw(alice), 0);

        vm.prank(alice);
        vault.redeem(shares, alice, alice);
    }

    /// @dev 链上年化视图：Aave / Comet 必须能报出合理范围内的 bps
    function test_fork_apy_views() public onlyFork {
        (AgicVault vault, PoolRegistry registry) = _newVault(USDC);
        AaveV3Adapter aaveAdapter = new AaveV3Adapter(address(vault), AAVE_POOL, USDC, A_BAS_USDC);
        CompoundV3Adapter cometAdapter = new CompoundV3Adapter(address(vault), COMET_USDC, USDC);

        uint256 aaveApy = aaveAdapter.apyBps();
        uint256 cometApy = cometAdapter.apyBps();

        // 稳定币池 0.5% ~ 15%，超出范围说明解码或换算错了
        assertGt(aaveApy, 50);
        assertLt(aaveApy, 1_500);
        assertGt(cometApy, 50);
        assertLt(cometApy, 1_500);

        // 注册后 poke 能把闲置资金投进利率更高的那个池
        _addSource(vault, registry, address(aaveAdapter));
        _addSource(vault, registry, address(cometAdapter));
        _deposit(address(vault), USDC, 1_000e6);

        address expected = aaveApy >= cometApy ? address(aaveAdapter) : address(cometAdapter);
        (address from, address to, uint256 amount) = vault.poke();

        assertEq(from, address(0));
        assertEq(to, expected);
        assertEq(amount, 100e6); // 默认单步 10%
    }
}
